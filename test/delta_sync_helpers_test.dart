import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/delta_sync.dart';

void main() {
  const sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  group('DeltaSyncer.isSha1', () {
    test('accepts 40 hex chars', () {
      expect(DeltaSyncer.isSha1(sha), isTrue);
      expect(DeltaSyncer.isSha1('a1b2c3d4e5' * 4), isTrue);
    });
    test('rejects wrong length', () {
      expect(DeltaSyncer.isSha1('a' * 39), isFalse);
      expect(DeltaSyncer.isSha1('a' * 41), isFalse);
    });
    test('rejects non-hex characters', () {
      expect(DeltaSyncer.isSha1('g' * 40), isFalse);
    });
  });

  group('DeltaSyncer.desiredRomFilename', () {
    test('uses <name>.<sha1>.nds', () {
      expect(DeltaSyncer.desiredRomFilename(sha, 'Pokemon', {}),
          'Pokemon.$sha.nds');
    });
    test('sanitises special characters', () {
      final f = DeltaSyncer.desiredRomFilename(sha, 'Pokemon: Platinum!', {});
      expect(f.contains(':'), isFalse);
      expect(f.contains('!'), isFalse);
      expect(f.contains('Pokemon'), isTrue);
    });
    test('avoids collisions by appending a counter', () {
      final f = DeltaSyncer.desiredRomFilename(
          sha, 'Pokemon', {'Pokemon.$sha.nds'.toLowerCase()});
      expect(f, 'Pokemon (2).$sha.nds');
    });
    test('falls back to "Game" when name is empty', () {
      expect(DeltaSyncer.desiredRomFilename(sha, '', {}), 'Game.$sha.nds');
    });
  });
}