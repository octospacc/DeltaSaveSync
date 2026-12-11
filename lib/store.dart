import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:saf/saf.dart';

import 'dsv.dart';
import 'saf_holder.dart';

class Entry {
  final String path;
  final String hash;
  final int size;
  final DateTime? modTime;

  Entry({
    required this.path,
    required this.hash,
    required this.size,
    this.modTime,
  });
}

abstract class Store {
  Future<List<Entry>> list({bool metadataOnly = false});
  Future<Stream<List<int>>> open(String name);
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified);

  /// Path used to preserve a file that would otherwise be overwritten.
  ///
  /// The default places conflicts under a `_conflicts/` subfolder. Stores that
  /// cannot create subdirectories (DraStic's custom SAF provider is the known
  /// offender) override this to use a flat sibling path instead.
  String conflictPath(String originalPath, String hash) {
    final ext = p.extension(originalPath);
    final base = ext.isEmpty
        ? originalPath
        : originalPath.substring(0, originalPath.length - ext.length);
    final prefix = hash.length >= 10 ? hash.substring(0, 10) : hash;
    return p.join('_conflicts', '$base.$prefix$ext');
  }
}

bool _ignored(String name) {
  for (final part in name.split('/')) {
    if (part == '_conflicts' || part.startsWith('.')) return true;
  }
  final base = name.split('/').last;
  if (RegExp(r'[-.](?:conflict)-[0-9a-f]{6,}(?:\.[^.]+)?$',
          caseSensitive: false)
      .hasMatch(base)) {
    return true;
  }
  return false;
}

String _cleanRelative(String value) {
  final parts = <String>[];
  for (final segment in value.replaceAll('\\', '/').split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') return '';
    parts.add(segment);
  }
  return parts.join('/');
}

Future<String> sha1OfStream(Stream<List<int>> stream) async {
  final digest = await sha1.bind(stream).first;
  return digest.toString();
}

/// Tee a stream so each chunk is both passed downstream and fed into SHA-1.
Stream<List<int>> teeWithSha1(
    Stream<List<int>> input, Sink<Digest> sink) async* {
  final hasher = sha1.startChunkedConversion(sink);
  await for (final chunk in input) {
    hasher.add(chunk);
    yield chunk;
  }
  hasher.close();
}

// -----------------------------------------------------------------------------
// Desktop / plain file-system store
// -----------------------------------------------------------------------------
class IoStore extends Store {
  final Directory root;
  final Set<String> extensions;

  IoStore(this.root, {Set<String> extensions = const {}})
      : extensions = extensions;

  @override
  Future<List<Entry>> list({bool metadataOnly = false}) async {
    final result = <Entry>[];
    await for (final e in root.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final rel = _cleanRelative(p.relative(e.path, from: root.path));
      if (rel.isEmpty || _ignored(rel)) continue;
      if (extensions.isNotEmpty &&
          !extensions.contains(p.extension(rel).toLowerCase())) {
        continue;
      }
      if (metadataOnly) {
        result.add(Entry(path: rel, hash: '', size: 0));
        continue;
      }
      final stat = await e.stat();
      List<int> bytes = await e.readAsBytes(); // ← was: var bytes = …
      if (rel.toLowerCase().endsWith('.dsv')) {
        bytes = normalizeDSV(bytes); // now List<int> = List<int>
      }
      final hash = sha1.convert(bytes).toString();
      result.add(Entry(
          path: rel, hash: hash, size: bytes.length, modTime: stat.modified));
    }
    return result;
  }

  @override
  Future<Stream<List<int>>> open(String name) async {
    final file = File(p.join(root.path, name));
    if (!await file.exists()) throw FileSystemException('not found', file.path);
    if (name.toLowerCase().endsWith('.dsv')) {
      final bytes = normalizeDSV(await file.readAsBytes());
      return Stream.value(bytes);
    }
    return file.openRead();
  }

  @override
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified) async {
    final file = File(p.join(root.path, name));
    await file.parent.create(recursive: true);
    final sink = file.openWrite();
    try {
      await sink.addStream(data);
    } finally {
      await sink.close();
    }
  }
}

// -----------------------------------------------------------------------------
// Android SAF store (content:// URIs)
// -----------------------------------------------------------------------------
class SafStore extends Store {
  final String rootUri;
  final Saf _saf;
  final Set<String> extensions;

  SafStore(this.rootUri, {Saf? saf, Set<String> extensions = const {}})
      : _saf = saf ?? globalSaf,
        extensions = extensions;

  /// DraStic's custom SAF provider rejects `createDirectory` and reports
  /// "_conflicts exists and is not a directory" for any attempt to create a
  /// subfolder. Material Files and the system Files app work fine.
  bool get _isFlatProvider => rootUri.contains('com.dsemu.drastic.provider');

  @override
  String conflictPath(String originalPath, String hash) {
    if (!_isFlatProvider) return super.conflictPath(originalPath, hash);

    final dir = p.dirname(originalPath);
    final name = p.basename(originalPath);
    final ext = p.extension(name);
    final base =
        ext.isEmpty ? name : name.substring(0, name.length - ext.length);
    final prefix = hash.length >= 10 ? hash.substring(0, 10) : hash;
    // Single dot: <base>-conflict-<hash>.<ext>
    final flat = '$base-conflict-$prefix$ext';
    return dir == '.' ? flat : p.join(dir, flat);
  }

  @override
  Future<List<Entry>> list({bool metadataOnly = false}) async {
    final result = <Entry>[];
    final skipped = <String>[];

    try {
      await for (final walkEntry in _saf.walk(rootUri)) {
        final rel = _cleanRelative(walkEntry.relativePath);
        if (rel.isEmpty || _ignored(rel)) continue;
        if (extensions.isNotEmpty &&
            !extensions.contains(p.extension(rel).toLowerCase())) {
          continue;
        }
        if (metadataOnly) {
          result.add(Entry(path: rel, hash: '', size: 0));
          continue;
        }
        final file = walkEntry.file;
        try {
          var bytes = await _collectBytes(await _saf.readFileStream(file.uri));
          if (rel.toLowerCase().endsWith('.dsv')) {
            bytes = normalizeDSV(bytes);
          }
          final hash = sha1.convert(bytes).toString();
          result.add(Entry(path: rel, hash: hash, size: bytes.length));
        } catch (e) {
          skipped.add('$rel: $e');
        }
      }
    } on SafException {
      for (final s in skipped) {
        debugPrint('SafStore.list skipped $s');
      }
      rethrow;
    }

    for (final s in skipped) {
      debugPrint('SafStore.list skipped $s');
    }
    return result;
  }

  @override
  Future<Stream<List<int>>> open(String name) async {
    final uri = await _findUri(name);
    if (uri == null) throw StateError('SAF file not found: $name');
    if (name.toLowerCase().endsWith('.dsv')) {
      final bytes =
          normalizeDSV(await _collectBytes(await _saf.readFileStream(uri)));
      return Stream.value(bytes);
    }
    return _saf.readFileStream(uri);
  }

  @override
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified) async {
    // Normalise: drop empty and "." segments, resolve "..".
    final parts = <String>[];
    for (final segment in name.replaceAll('\\', '/').split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (parts.isNotEmpty) parts.removeLast();
        continue;
      }
      parts.add(segment);
    }
    if (parts.isEmpty) {
      throw StateError(
          'SafStore.write: refusing to write "$name" (empty path after cleaning)');
    }
    final fileName = parts.removeLast();
    if (fileName.isEmpty) {
      throw StateError(
          'SafStore.write: refusing to write "$name" (empty filename)');
    }

    String parentUri;
    if (parts.isEmpty) {
      parentUri = rootUri;
    } else {
      if (_isFlatProvider) {
        throw StateError('SafStore.write: refusing to create subdirectory '
            '"${parts.join("/")}" inside ${_providerLabel(rootUri)}. '
            'Use flat paths for this provider.');
      }
      try {
        final dir = await _saf.mkdirp(rootUri, parts);
        parentUri = dir.uri; // NOT toString()
      } on SafException catch (e) {
        debugPrint('SafStore.write: mkdirp($parts) failed: ${e.message}');
        rethrow;
      }
    }

    // Delete an existing document with the same name (case-insensitively)
    // before writing. saf's writeFileStream always creates; providers such as
    // Drastic's return null for create-on-existing, which saf surfaces as
    // SafNotFoundException. Without this step the second sync of any file
    // fails.
    final existing = await _findChildUri(parentUri, fileName);
    if (existing != null) {
      try {
        await _saf.delete(existing);
      } catch (e) {
        debugPrint('SafStore.write: could not delete existing "$fileName" '
            '($existing): $e');
        // If the delete failed, we cannot safely overwrite; let the caller
        // treat this as a skip rather than silently losing data.
        throw StateError('could not replace existing "$fileName": $e');
      }
    }

    try {
      await _saf.writeFileStream(parentUri, fileName, _mimeFor(fileName), data);
    } on SafException catch (e) {
      debugPrint('SafStore.write: writeFileStream("$fileName") to $parentUri '
          'failed: ${e.message}');
      rethrow;
    }
  }

  /// Finds a direct child of [parentUri] named [name], falling back to a
  /// case-insensitive match. Walks only [parentUri], not the whole tree, so
  /// this is cheap even for large folders.
  Future<String?> _findChildUri(String parentUri, String name) async {
    String? caseInsensitive;
    try {
      await for (final entry in _saf.walk(parentUri)) {
        final rel = _cleanRelative(entry.relativePath);
        // Direct children only: no slash.
        if (rel.contains('/')) continue;
        if (rel == name) return entry.file.uri;
        if (caseInsensitive == null &&
            rel.toLowerCase() == name.toLowerCase()) {
          caseInsensitive = entry.file.uri;
        }
      }
    } on SafException catch (e) {
      // If the folder genuinely can't be listed, treat as "not present";
      // the subsequent writeFileStream will produce the real error.
      debugPrint('SafStore.write: could not list $parentUri: ${e.message}');
    }
    return caseInsensitive;
  }

  Future<String?> _findUri(String target) async {
    String? caseInsensitive;
    try {
      await for (final entry in _saf.walk(rootUri)) {
        final rel = _cleanRelative(entry.relativePath);
        if (rel == target) return entry.file.uri;
        if (caseInsensitive == null &&
            rel.toLowerCase() == target.toLowerCase()) {
          caseInsensitive = entry.file.uri;
        }
      }
    } on SafException {
      rethrow;
    }
    return caseInsensitive;
  }

  static String _mimeFor(String name) {
    switch (p.extension(name).toLowerCase()) {
      case '.nds':
      case '.sav':
      case '.dsv':
        return 'application/octet-stream';
      default:
        return 'application/octet-stream';
    }
  }

  static String _providerLabel(String uri) {
    try {
      return Uri.parse(uri).authority;
    } catch (_) {
      return uri;
    }
  }

  static Future<List<int>> _collectBytes(Stream<List<int>> s) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in s) {
      b.add(chunk);
    }
    return b.takeBytes();
  }
}
