import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:saves_sync/store.dart';

/// In-memory Store for tests. Hashes files with sha1 exactly as IoStore does.
class MemoryStore extends Store {
  final Map<String, List<int>> files = {};

  MemoryStore([Map<String, List<int>>? initial]) {
    if (initial != null) {
      initial.forEach((k, v) => files[k] = List<int>.from(v));
    }
  }

  @override
  Future<List<Entry>> list({bool metadataOnly = false}) async {
    final out = <Entry>[];
    for (final e in files.entries) {
      if (_ignored(e.key)) continue;
      final hash =
          metadataOnly ? '' : sha1.convert(e.value).toString();
      out.add(Entry(
          path: e.key, hash: hash, size: e.value.length));
    }
    out.sort((a, b) => a.path.compareTo(b.path));
    return out;
  }

  @override
  Future<Stream<List<int>>> open(String name) async {
    final data = files[name];
    if (data == null) throw StateError('not found: $name');
    return Stream.value(List<int>.from(data));
  }

  @override
  Future<void> write(
      String name, Stream<List<int>> data, int size, DateTime modified) async {
    final bytes = <int>[];
    await for (final c in data) {
      bytes.addAll(c);
    }
    files[name] = bytes;
  }
}

bool _ignored(String name) {
  for (final part in name.split('/')) {
    if (part == '_conflicts' || part.startsWith('.')) return true;
  }
  return false;
}