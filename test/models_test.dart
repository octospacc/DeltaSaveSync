import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/models.dart';

void main() {
  group('LocalRecord canonicalJson', () {
    test('sorts keys recursively', () {
      final out = LocalRecord.canonicalJson({
        'b': 1,
        'a': {'z': 2, 'y': 3},
      });
      expect(out, '{"a":{"y":3,"z":2},"b":1}');
    });

    test('emits arrays preserving order', () {
      expect(LocalRecord.canonicalJson([3, 1, 2]), '[3,1,2]');
    });

    test('escapes strings with jsonEncode', () {
      expect(LocalRecord.canonicalJson('a"b'), '"a\\"b"');
    });
  });

  group('LocalRecord.computeSha1Hash', () {
    test('is stable for identical payloads', () {
      final r1 = LocalRecord(
        type: gameRecordType,
        identifier: 'abc',
        record: {'name': 'x', 'filename': 'x.nds'},
      );
      final r2 = LocalRecord(
        type: gameRecordType,
        identifier: 'abc',
        record: {'filename': 'x.nds', 'name': 'x'},
      );
      expect(r1.computeSha1Hash(), r2.computeSha1Hash());
    });

    test('excludes the stored sha1Hash field', () {
      final r = LocalRecord(
        type: gameRecordType,
        identifier: 'abc',
        record: {'name': 'x'},
        sha1Hash: 'deadbeef',
      );
      final initial = r.computeSha1Hash();
      r.sha1Hash = 'other';
      expect(r.computeSha1Hash(), initial);
    });

    test('changes when a record field changes', () {
      final base = LocalRecord(
        type: gameRecordType,
        identifier: 'abc',
        record: {'name': 'a'},
      );
      final changed = LocalRecord(
        type: gameRecordType,
        identifier: 'abc',
        record: {'name': 'b'},
      );
      expect(base.computeSha1Hash(), isNot(changed.computeSha1Hash()));
    });
  });

  group('LocalRecord JSON round-trip', () {
    test('preserves unknown top-level fields', () {
      final source = {
        'type': 'Game',
        'identifier': 'id',
        'record': {'filename': 'g.nds'},
        'files': <dynamic>[],
        'relationships': <String, dynamic>{},
        'sha1Hash': 'abc',
        'futureField': {'enabled': true},
      };
      final rec = LocalRecord.fromJson(source);
      expect(rec.toJson()['futureField'], {'enabled': true});
    });

    test('files survive round-trip', () {
      final source = {
        'type': 'GameSave',
        'identifier': 'g1',
        'record': {'sha1': 'a', 'modifiedDate': 1},
        'files': [
          {
            'identifier': 'gameSave',
            'sha1Hash': 'a',
            'size': 8192,
            'remoteIdentifier': '/delta emulator/x',
            'versionIdentifier': 'rev',
          }
        ],
        'relationships': <String, dynamic>{},
      };
      final rec = LocalRecord.fromJson(source);
      final file = rec.file('gameSave');
      expect(file, isNotNull);
      expect(file!.sha1Hash, 'a');
      expect(file.size, 8192);
      expect(file.versionIdentifier, 'rev');
    });
  });

  group('LocalRecord.isDsGame', () {
    test('accepts explicit "ds"', () {
      final r = LocalRecord(
        type: gameRecordType,
        identifier: 'x',
        record: {'type': 'ds'},
      );
      expect(r.isDsGame(), isTrue);
    });

    test('accepts reverse-DNS .ds identifier', () {
      final r = LocalRecord(
        type: gameRecordType,
        identifier: 'x',
        record: {'type': 'com.rileytestut.delta.game.ds'},
      );
      expect(r.isDsGame(), isTrue);
    });

    test('accepts .nds filename when type is absent', () {
      final r = LocalRecord(
        type: gameRecordType,
        identifier: 'x',
        record: {'filename': 'game.nds'},
      );
      expect(r.isDsGame(), isTrue);
    });

    test('rejects .gba', () {
      final r = LocalRecord(
        type: gameRecordType,
        identifier: 'x',
        record: {'type': 'gba', 'filename': 'x.gba'},
      );
      expect(r.isDsGame(), isFalse);
    });
  });

  group('newDsGameRecord', () {
    test('has the expected shape', () {
      final r = newDsGameRecord('abc123', 'Pokemon');
      expect(r.type, gameRecordType);
      expect(r.identifier, 'abc123');
      expect(r.record['filename'], 'abc123.nds');
      expect(r.relationships['gameCollection'],
          {'type': gameCollectionType, 'identifier': dsCollectionIdentifier});
      expect(r.file(gameRomFileId)!.sha1Hash, 'abc123');
    });
  });

  group('newDsGameCollectionRecord', () {
    test('uses Delta system identifier', () {
      final r = newDsGameCollectionRecord();
      expect(r.type, gameCollectionType);
      expect(r.identifier, dsCollectionIdentifier);
      expect(r.record, {'index': 2004});
    });
  });

  group('appleReferenceTime', () {
    test('is zero at 2001-01-01T00:00:00Z', () {
      expect(appleReferenceTime(DateTime.utc(2001)), 0);
    });

    test('rounds microseconds', () {
      final t = DateTime.utc(2001, 1, 1, 0, 0, 1, 500, 250);
      expect(appleReferenceTime(t), closeTo(1.50025, 1e-9));
    });
  });
}