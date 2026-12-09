import 'dart:async';
import 'package:path/path.dart' as p;
import 'store.dart';

enum Direction { bidirectional, upload, download }

class SyncState {
  final String localHash;
  final String remoteHash;
  SyncState(this.localHash, this.remoteHash);

  Map<String, dynamic> toJson() =>
      {'local_hash': localHash, 'remote_hash': remoteHash};

  factory SyncState.fromJson(Map<String, dynamic> j) =>
      SyncState(j['local_hash'] as String, j['remote_hash'] as String);
}

class SyncResult {
  int copied = 0;
  int skipped = 0;
  int conflicts = 0;
}

class SyncEngine {
  final Store local;
  final Store remote;
  final Direction direction;
  final Map<String, SyncState> state;

  SyncEngine({
    required this.local,
    required this.remote,
    required this.direction,
    required this.state,
  });

  Future<SyncResult> run() async {
    final result = SyncResult();
    final localEntries = await _index(local);
    final remoteEntries = await _index(remote);
    final names = {...localEntries.keys, ...remoteEntries.keys}.toList()
      ..sort();

    for (final name in names) {
      final l = localEntries[name];
      final r = remoteEntries[name];
      switch (direction) {
        case Direction.upload:
          await _upload(name, l, r, result);
          break;
        case Direction.download:
          await _download(name, l, r, result);
          break;
        case Direction.bidirectional:
          await _bidirectional(name, l, r, result);
          break;
      }
    }
    return result;
  }

  Future<void> _upload(String name, Entry? l, Entry? r, SyncResult out) async {
    if (l == null) return;
    if (r != null && l.hash == r.hash) {
      out.skipped++;
      return;
    }
    if (r != null) {
      await _preserve(remote, name, r);
      out.conflicts++;
    }
    await _copy(local, remote, l, name);
    out.copied++;
  }

  Future<void> _download(
      String name, Entry? l, Entry? r, SyncResult out) async {
    if (r == null) return;
    if (l != null && l.hash == r.hash) {
      out.skipped++;
      return;
    }
    if (l != null) {
      await _preserve(local, name, l);
      out.conflicts++;
    }
    await _copy(remote, local, r, name);
    out.copied++;
  }

  Future<void> _bidirectional(
      String name, Entry? l, Entry? r, SyncResult out) async {
    if (l == null && r == null) return;
    if (l == null) {
      await _copy(remote, local, r!, name);
      state[name] = SyncState(r.hash, r.hash);
      out.copied++;
      return;
    }
    if (r == null) {
      await _copy(local, remote, l, name);
      state[name] = SyncState(l.hash, l.hash);
      out.copied++;
      return;
    }
    if (l.hash == r.hash) {
      state[name] = SyncState(l.hash, r.hash);
      out.skipped++;
      return;
    }
    final baseline = state[name];
    if (baseline != null &&
        l.hash == baseline.localHash &&
        r.hash == baseline.remoteHash) {
      out.skipped++;
      return;
    }
    final localChanged = baseline != null && l.hash != baseline.localHash;
    final remoteChanged = baseline != null && r.hash != baseline.remoteHash;
    if (localChanged && !remoteChanged) {
      await _preserve(remote, name, r);
      await _copy(local, remote, l, name);
      state[name] = SyncState(l.hash, l.hash);
      out.copied++;
    } else if (remoteChanged && !localChanged) {
      await _preserve(local, name, l);
      await _copy(remote, local, r, name);
      state[name] = SyncState(r.hash, r.hash);
      out.copied++;
    } else {
      // Unresolved conflict: preserve both, DO NOT update state.
      await _preserve(local, name, l);
      await _preserve(remote, name, r);
      out.conflicts++;
    }
  }

  Future<Map<String, Entry>> _index(Store store) async {
    final entries = await store.list();
    final map = <String, Entry>{};
    for (final e in entries) {
      final cleaned = _cleanRelative(e.path);
      if (cleaned.isEmpty || _ignored(cleaned)) continue;
      if (map.containsKey(cleaned)) {
        throw StateError('duplicate file path "$cleaned"');
      }
      map[cleaned] = e;
    }
    return map;
  }

  Future<void> _copy(Store from, Store to, Entry entry, String dest) async {
    final stream = await from.open(entry.path);
    await to.write(dest, stream, entry.size, entry.modTime ?? DateTime.now());
  }

  Future<void> _preserve(
      Store destination, String original, Entry entry) async {
    final conflict = _conflictName(original, entry.hash);
    await _copy(destination, destination, entry, conflict);
  }

  static String _conflictName(String name, String hash) {
    final ext = p.extension(name);
    final base = name.substring(0, name.length - ext.length);
    final prefix = hash.length >= 10 ? hash.substring(0, 10) : hash;
    return p.join('_conflicts', '$base.$prefix$ext');
  }
}

String _cleanRelative(String v) {
  final parts = <String>[];
  for (final p in v.replaceAll('\\', '/').split('/')) {
    if (p.isEmpty || p == '.') continue;
    if (p == '..') return '';
    parts.add(p);
  }
  return parts.join('/');
}

bool _ignored(String name) {
  for (final part in name.split('/')) {
    if (part == '_conflicts' || part.startsWith('.')) return true;
  }
  return false;
}