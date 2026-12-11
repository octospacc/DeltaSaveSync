import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/pkce.dart';

void main() {
  group('Pkce.generateVerifier', () {
    test('produces 64 chars from the RFC 7636 unreserved set', () {
      final v = Pkce.generateVerifier();
      expect(v.length, 64);
      expect(RegExp(r'^[A-Za-z0-9\-._~]+$').hasMatch(v), isTrue);
    });

    test('is random across calls', () {
      final a = Pkce.generateVerifier();
      final b = Pkce.generateVerifier();
      expect(a, isNot(b));
    });
  });

  group('Pkce.challenge', () {
    test('matches base64url(sha256(verifier)) without padding', () {
      const verifier = 'abc';
      final expected = base64Url
          .encode(sha256.convert(utf8.encode(verifier)).bytes)
          .replaceAll('=', '');
      expect(Pkce.challenge(verifier), expected);
    });

    test('contains no padding or +/', () {
      final c = Pkce.challenge(Pkce.generateVerifier());
      expect(c.contains('='), isFalse);
      expect(c.contains('+'), isFalse);
      expect(c.contains('/'), isFalse);
    });
  });
}