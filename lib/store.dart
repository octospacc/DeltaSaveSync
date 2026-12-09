import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:saf/saf.dart';

import 'store.dart'; // Entry, sha1OfStream

class Entry {
  final String path;
  final String hash;
  final int size;
  final DateTime? modTime;
  Entry(
      {required this.path,
      required this.hash,
      required this.size,
      this.modTime});
}

abstract class Store {
  Future<List<Entry>> list({bool metadataOnly = false});
  Future<Stream<List<int>>> open(String name);
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified);
}

String _cleanRelative(String value) {
  final v = value.replaceAll('\\', '/');
  final parts = <String>[];
  for (final p in v.split('/')) {
    if (p.isEmpty || p == '.') continue;
    if (p == '..') return '';
    parts.add(p);
  }
  return parts.join('/');
}

Future<String> sha1OfStream(Stream<List<int>> stream) async {
  final digest = await sha1.bind(stream).first;
  return digest.toString();
}

/// Tee a stream so each chunk is both passed downstream and fed into SHA-1.
/// Emits the resulting digest to [sink] when the input completes.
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
class IoStore implements Store {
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
      final hash = await sha1OfStream(e.openRead());
      result.add(Entry(
          path: rel, hash: hash, size: stat.size, modTime: stat.modified));
    }
    return result;
  }

  @override
  Future<Stream<List<int>>> open(String name) async {
    final file = File(p.join(root.path, name));
    if (!await file.exists()) throw FileSystemException('not found', file.path);
    return file.openRead();
  }

  @override
  Future<void> write(String name, Stream<List<int>> data, int size,
      DateTime modified) async {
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
//
// Uses the recursive `listFiles`/`listDirs` API (stable across saf 1.x/2.x)
// instead of `walk`, because `SafWalkEntry` in saf 2.x does not expose
// `name`, `uri` or `length`. `SafDocumentFile` from listFiles/listDirs does.
class SafStore implements Store {
  final String rootUri;
  final Saf _saf;
  final Set<String> extensions;

  SafStore(this.rootUri, {Saf? saf, Set<String> extensions = const {}})
      : _saf = saf ?? Saf(),
        extensions = extensions;

  @override
  Future<List<Entry>> list({bool metadataOnly = false}) async {
    final result = <Entry>[];
    await for (final walkEntry in _saf.walk(rootUri)) {
      final file = walkEntry.file;
      final rel = walkEntry.relativePath;
      if (rel.isEmpty || _ignored(rel)) continue;
      if (extensions.isNotEmpty &&
          !extensions.contains(p.extension(rel).toLowerCase())) {
        continue;
      }
      if (metadataOnly) {
        result.add(Entry(path: rel, hash: '', size: 0));
        continue;
      }
      final stream = await _saf.readFileStream(file.uri);
      final hash = await sha1OfStream(stream);
      result.add(Entry(path: rel, hash: hash, size: file.length ?? 0));
    }
    return result;
  }

  @override
  Future<Stream<List<int>>> open(String name) async {
    final uri = await _findUri(name);
    if (uri == null) throw StateError('SAF file not found: $name');
    return _saf.readFileStream(uri);
  }

  @override
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified) async {
    final parts = name.replaceAll('\\', '/').split('/');
    final fileName = parts.removeLast();
    final parentUri =
        parts.isEmpty ? rootUri : (await _saf.mkdirp(rootUri, parts)).uri;
    await _saf.writeFileStream(parentUri, fileName, _mimeFor(fileName), data);
  }

  Future<String?> _findUri(String target) async {
    await for (final walkEntry in _saf.walk(rootUri)) {
      if (walkEntry.relativePath == target) {
        return walkEntry.file.uri;
      }
    }
    return null;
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
}

bool _ignored(String name) {
  for (final part in name.split('/')) {
    if (part == '_conflicts' || part.startsWith('.')) return true;
  }
  return false;
}