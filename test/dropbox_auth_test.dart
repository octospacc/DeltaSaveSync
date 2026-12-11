import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saves_sync/dropbox_auth.dart';
import 'package:saves_sync/token_storage.dart';

void main() {
  group('DropboxTokens.fromJson', () {
    test('parses a code-exchange response', () {
      final base = DateTime(2026, 1, 1);
      final t = DropboxTokens.fromJson({
        'access_token': 'at',
        'refresh_token': 'rt',
        'expires_in': 14400,
      }, now: base);
      expect(t.accessToken, 'at');
      expect(t.refreshToken, 'rt');
      expect(t.expiresAt, base.add(const Duration(hours: 4)));
      expect(t.isExpired(now: base.add(const Duration(hours: 1))), isFalse);
      expect(t.isExpired(now: base.add(const Duration(hours: 5))), isTrue);
    });

    test('parses a refresh response (no refresh_token)', () {
      final t = DropboxTokens.fromJson(
          {'access_token': 'at', 'expires_in': 14400});
      expect(t.refreshToken, isNull);
    });

    test('throws when access_token is missing', () {
      expect(() => DropboxTokens.fromJson({'expires_in': 10}),
          throwsA(isA<FormatException>()));
    });
  });

  group('DropboxAuth with injected storage and browser', () {
    test('signIn stores the refresh token and returns true', () async {
      final storage = InMemoryTokenStorage();
      final httpClient = MockClient((req) async {
        // Token exchange
        return http.Response(
          jsonEncode({
            'access_token': 'at1',
            'refresh_token': 'rt1',
            'expires_in': 14400,
          }),
          200,
        );
      });

      final auth = DropboxAuth(
        appKey: 'key',
        redirectUri: 'savesync://callback',
        callbackScheme: 'savesync',
        storage: storage,
        httpClient: httpClient,
        browserOpener: (url, scheme) async {
          // Simulate the Dropbox redirect carrying a code.
          return 'savesync://callback?code=abc';
        },
      );

      final ok = await auth.signIn();
      expect(ok, isTrue);
      expect(await storage.read('dropbox.refresh_token'), 'rt1');
      expect(await auth.accessToken(), 'at1');
    });

    test('signIn returns false when the browser is cancelled', () async {
      final auth = DropboxAuth(
        appKey: 'key',
        redirectUri: 'savesync://callback',
        callbackScheme: 'savesync',
        storage: InMemoryTokenStorage(),
        httpClient: MockClient((_) async => http.Response('', 500)),
        browserOpener: (_, __) async => null,
      );
      expect(await auth.signIn(), isFalse);
    });

    test('restore returns false when no refresh token exists', () async {
      final auth = DropboxAuth(
        appKey: 'key',
        redirectUri: 'savesync://callback',
        callbackScheme: 'savesync',
        storage: InMemoryTokenStorage(),
        httpClient: MockClient((_) async => http.Response('', 500)),
      );
      expect(await auth.restore(), isFalse);
    });

    test('accessToken refreshes via the stored refresh token', () async {
      final storage = InMemoryTokenStorage();
      await storage.write('dropbox.refresh_token', 'rt1');
      var calls = 0;
      final httpClient = MockClient((req) async {
        calls++;
        return http.Response(
          jsonEncode({'access_token': 'at$calls', 'expires_in': 14400}),
          200,
        );
      });

      final auth = DropboxAuth(
        appKey: 'key',
        redirectUri: 'savesync://callback',
        callbackScheme: 'savesync',
        storage: storage,
        httpClient: httpClient,
      );
      expect(await auth.restore(), isTrue);
      expect(await auth.accessToken(), 'at1');
      expect(await auth.accessToken(), 'at1'); // cached, no second call
      expect(calls, 1);
    });

    test('signOut clears the refresh token', () async {
      final storage = InMemoryTokenStorage();
      await storage.write('dropbox.refresh_token', 'rt1');
      final auth = DropboxAuth(
        appKey: 'key',
        redirectUri: 'savesync://callback',
        callbackScheme: 'savesync',
        storage: storage,
        httpClient: MockClient((_) async => http.Response('', 500)),
      );
      await auth.signOut();
      expect(await storage.read('dropbox.refresh_token'), isNull);
    });
  });
}