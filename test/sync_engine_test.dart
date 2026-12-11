import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/store.dart';
import 'package:saves_sync/sync_engine.dart';

import 'memory_store.dart';

void main() {
  group('SyncEngine upload', () {
    test('copies a new file to the remote', () async {
      final local = MemoryStore({'a.nds': [1, 2, 3]});
      final remote = MemoryStore();
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.upload,
        state: {},
      ).run();
      expect(r.copied, 1);
      expect(remote.files['a.nds'], [1, 2, 3]);
    });

    test('skips identical files', () async {
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [1]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.upload,
        state: {},
      ).run();
      expect(r.skipped, 1);
      expect(r.copied, 0);
    });

    test('preserves the existing remote before overwriting', () async {
      final local = MemoryStore({'a': [2]});
      final remote = MemoryStore({'a': [1]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.upload,
        state: {},
      ).run();
      expect(r.copied, 1);
      expect(r.conflicts, 1);
      expect(remote.files['a'], [2]);
      final conflicts = remote.files.keys
          .where((k) => k.startsWith('_conflicts/'))
          .toList();
      expect(conflicts, hasLength(1));
    });
  });

  group('SyncEngine download', () {
    test('copies a new file to the local', () async {
      final local = MemoryStore();
      final remote = MemoryStore({'a': [9]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.download,
        state: {},
      ).run();
      expect(r.copied, 1);
      expect(local.files['a'], [9]);
    });

    test('preserves the existing local before overwriting', () async {
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [2]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.download,
        state: {},
      ).run();
      expect(r.copied, 1);
      expect(r.conflicts, 1);
      expect(local.files['a'], [2]);
    });
  });

  group('SyncEngine bidirectional', () {
    test('uploads when only local is present', () async {
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore();
      final state = <String, SyncState>{};
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r.copied, 1);
      expect(state['a']!.localHash, state['a']!.remoteHash);
    });

    test('downloads when only remote is present', () async {
      final local = MemoryStore();
      final remote = MemoryStore({'a': [1]});
      final state = <String, SyncState>{};
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r.copied, 1);
      expect(local.files['a'], [1]);
    });

    test('skips when both sides are identical', () async {
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [1]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: {},
      ).run();
      expect(r.skipped, 1);
      expect(r.copied, 0);
    });

    test('uploads when only local changed since baseline', () async {
      final hashA = (await MemoryStore({'a': [1]}).list()).first.hash;
      final hashB = (await MemoryStore({'a': [2]}).list()).first.hash;
      final local = MemoryStore({'a': [2]}); // new
      final remote = MemoryStore({'a': [1]}); // old
      final state = {
        'a': SyncState(hashA, hashA),
      };
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r.copied, 1);
      expect(remote.files['a'], [2]);
      expect(state['a']!.localHash, hashB);
    });

    test('downloads when only remote changed since baseline', () async {
      final hashA = (await MemoryStore({'a': [1]}).list()).first.hash;
      final hashB = (await MemoryStore({'a': [2]}).list()).first.hash;
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [2]});
      final state = {
        'a': SyncState(hashA, hashA),
      };
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r.copied, 1);
      expect(local.files['a'], [2]);
      expect(state['a']!.remoteHash, hashB);
    });

    test('reports a conflict when both sides changed', () async {
      final base = (await MemoryStore({'a': [0]}).list()).first.hash;
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [2]});
      final state = {
        'a': SyncState(base, base),
      };
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r.conflicts, 1);
      expect(local.files['a'], [1]);
      expect(remote.files['a'], [2]);
      // State must NOT be advanced for an unresolved conflict.
      expect(state['a']!.localHash, base);
    });

    test('second call after conflict also reports it', () async {
      final base = (await MemoryStore({'a': [0]}).list()).first.hash;
      final local = MemoryStore({'a': [1]});
      final remote = MemoryStore({'a': [2]});
      final state = {
        'a': SyncState(base, base),
      };
      await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      final r2 = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.bidirectional,
        state: state,
      ).run();
      expect(r2.conflicts, 1);
    });
  });

  group('SyncEngine conflict naming', () {
    test('uses <_conflicts>/<stem>.<hash10><ext>', () async {
      final local = MemoryStore({'sub/a.txt': [2]});
      final remote = MemoryStore({'sub/a.txt': [1]});
      final r = await SyncEngine(
        local: local,
        remote: remote,
        direction: Direction.upload,
        state: {},
      ).run();
      expect(r.conflicts, 1);
      final conflictPath =
          remote.files.keys.firstWhere((k) => k.startsWith('_conflicts/'));
      expect(conflictPath, startsWith('_conflicts/sub/a.'));
      expect(conflictPath, endsWith('.txt'));
    });
  });
}