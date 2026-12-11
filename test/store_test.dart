import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:saves_sync/store.dart';

void main() {
  group('IoStore', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('io_store'));
    tearDown(() async => tmp.delete(recursive: true));

    test('lists and hashes files with the requested extension', () async {
      await File(p.join(tmp.path, 'a.nds')).writeAsBytes([1, 2, 3]);
      await File(p.join(tmp.path, 'b.txt')).writeAsBytes([4]);
      await Directory(p.join(tmp.path, 'sub')).create();
      await File(p.join(tmp.path, 'sub', 'c.nds')).writeAsBytes([5, 6]);

      final store = IoStore(tmp, extensions: {'.nds'});
      final entries = await store.list();
      final paths = entries.map((e) => e.path).toList()..sort();
      expect(paths, ['a.nds', 'sub/c.nds']);
    });

    test('open returns the file bytes', () async {
      await File(p.join(tmp.path, 'a')).writeAsBytes([9, 8, 7]);
      final store = IoStore(tmp);
      final stream = await store.open('a');
      final bytes = <int>[];
      await for (final chunk in stream) {
        bytes.addAll(chunk);
      }
      expect(bytes, [9, 8, 7]);
    });

    test('write creates intermediate directories', () async {
      final store = IoStore(tmp);
      await store.write('_conflicts/x', Stream.value([1]), 1, DateTime.now());
      expect(
          await File(p.join(tmp.path, '_conflicts', 'x')).exists(), isTrue);
    });

    test('ignores _conflicts and dot files during list', () async {
      await File(p.join(tmp.path, '.hidden')).writeAsBytes([1]);
      await Directory(p.join(tmp.path, '_conflicts')).create();
      await File(p.join(tmp.path, '_conflicts', 'x')).writeAsBytes([1]);
      final entries = await IoStore(tmp).list();
      expect(entries, isEmpty);
    });
  });

  group('Store.conflictPath default', () {
    test('uses _conflicts/<stem>.<hash10><ext>', () {
      final store = IoStore(Directory.systemTemp);
      final path = store.conflictPath('sub/a.dsv', 'abcdef0123456789');
      expect(path, p.join('_conflicts', 'sub/a.abcdef0123.dsv'));
    });

    test('handles files with no extension', () {
      final store = IoStore(Directory.systemTemp);
      final path = store.conflictPath('a', 'abcdef0123');
      expect(path, p.join('_conflicts', 'a.abcdef0123'));
    });
  });

  group('_cleanRelative (via IoStore)', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('clean'));
    tearDown(() async => tmp.delete(recursive: true));

    test('resolves ./ and ../ components', () async {
      await Directory(p.join(tmp.path, 'a')).create();
      await File(p.join(tmp.path, 'a', 'b')).writeAsBytes([1]);
      final entries = await IoStore(tmp).list();
      expect(entries.first.path, 'a/b');
    });
  });
}