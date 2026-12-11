import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/dsv.dart';

void main() {
  group('normalizeSave', () {
    test('passes .sav through untouched', () {
      final data = List<int>.generate(8192, (i) => i & 0xff);
      expect(normalizeSave(data, extension: '.sav'), data);
    });

    test('passes power-of-two .dsv through untouched', () {
      final data = List<int>.filled(8192, 0x42);
      expect(normalizeSave(data, extension: '.dsv'), data);
    });

    test('trims .dsv padding down to the previous power of two', () {
      final data = List<int>.generate(8314, (i) => i & 0xff);
      final trimmed = normalizeSave(data, extension: '.dsv');
      expect(trimmed.length, 8192);
      expect(trimmed.sublist(0, 16), data.sublist(0, 16));
    });

    test('trims 600 to 512', () {
      final data = List<int>.generate(600, (i) => i & 0xff);
      expect(normalizeSave(data, extension: '.dsv').length, 512);
    });

    test('does not trim below 512 bytes', () {
      final data = List<int>.generate(500, (i) => i & 0xff);
      expect(normalizeSave(data, extension: '.dsv').length, 500);
    });

    test('strips a DeSmuME footer when present', () {
      // 8192 bytes payload + 40-byte footer.
      final payload = Uint8List(8192)..fillRange(0, 8192, 0xaa);
      final footer = Uint8List(40);
      footer[4] = 0x00;
      footer[5] = 0x20;
      footer[6] = 0x00;
      footer[7] = 0x00; // little-endian 8192
      footer.setRange(24, 24 + '|-DESMUME SAVE-|'.length,
          '|-DESMUME SAVE-|'.codeUnits);
      final input = [...payload, ...footer];
      final out = normalizeSave(input, extension: '.dsv');
      expect(out.length, 8192);
      expect(out, payload);
    });

    test('ignores .dsv files that do not end with the footer cookie', () {
      final data = List<int>.generate(8314, (i) => i & 0xff);
      // Ensure the last 16 bytes are not the cookie.
      data[data.length - 1] = 0x00;
      final out = normalizeSave(data, extension: '.dsv');
      // Normalise should still trim via the power-of-two path.
      expect(out.length, 8192);
    });
  });
}