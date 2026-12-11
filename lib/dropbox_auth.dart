import 'dart:async';
import 'dart:convert';

import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;

import 'pkce.dart';
import 'token_storage.dart';

const _authorizeUrl = 'https://www.dropbox.com/oauth2/authorize';
const _tokenUrl = 'https://api.dropboxapi.com/oauth2/token';
const _refreshTokenKey = 'dropbox.refresh_token';

class DropboxTokens {
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;

  DropboxTokens({
    required this.accessToken,
    this.refreshToken,
    required this.expiresAt,
  });

  /// Parses a response from `POST /oauth2/token`.
  ///
  /// Expected keys: `access_token`, `expires_in`, and (for the first leg of
  /// PKCE) `refresh_token`. Tests can call this directly with a canned body.
  factory DropboxTokens.fromJson(Map<String, dynamic> json, {DateTime? now}) {
    final access = json['access_token'] as String?;
    if (access == null || access.isEmpty) {
      throw const FormatException('missing access_token');
    }
    final expiresIn = int.tryParse('${json['expires_in'] ?? '0'}') ?? 0;
    final base = now ?? DateTime.now();
    return DropboxTokens(
      accessToken: access,
      refreshToken: json['refresh_token'] as String?,
      expiresAt: base.add(Duration(seconds: expiresIn > 0 ? expiresIn : 3600)),
    );
  }

  bool isExpired({DateTime? now}) {
    final reference = now ?? DateTime.now();
    return reference.isAfter(
      expiresAt.subtract(const Duration(seconds: 30)),
    );
  }
}

/// Signature for the "open a browser, wait for the callback" step.
typedef BrowserOpener = Future<String?> Function(
    Uri authorizationUrl, String callbackScheme);

class DropboxAuth {
  final String appKey;
  final String redirectUri;
  final String callbackScheme;
  final TokenStorage storage;
  final http.Client _http;
  final BrowserOpener _openBrowser;

  String? _accessToken;
  DateTime? _accessExpiry;

  DropboxAuth({
    required this.appKey,
    required this.redirectUri,
    required this.callbackScheme,
    required this.storage,
    http.Client? httpClient,
    BrowserOpener? browserOpener,
  })  : _http = httpClient ?? http.Client(),
        _openBrowser = browserOpener ?? _defaultBrowserOpener;

  static Future<String?> _defaultBrowserOpener(Uri url, String scheme) async {
    try {
      return await FlutterWebAuth2.authenticate(
        url: url.toString(),
        callbackUrlScheme: scheme,
      );
    } catch (_) {
      return null;
    }
  }

  /// Loads the stored refresh token, if any, and caches an access token on
  /// first use. Safe to call multiple times.
  Future<bool> restore() async {
    final refresh = await storage.read(_refreshTokenKey);
    if (refresh == null || refresh.isEmpty) return false;
    try {
      final tokens = await _refresh(refresh);
      _accessToken = tokens.accessToken;
      _accessExpiry = tokens.expiresAt;
      return true;
    } catch (_) {
      await storage.delete(_refreshTokenKey);
      return false;
    }
  }

  bool get isSignedIn => _accessToken != null;

  /// Runs the OAuth2 PKCE flow, stores the refresh token, and caches an
  /// access token. Returns true on success.
  Future<bool> signIn() async {
    final verifier = Pkce.generateVerifier();
    final challenge = Pkce.challenge(verifier);
    final url = Uri.parse(_authorizeUrl).replace(queryParameters: {
      'client_id': appKey,
      'response_type': 'code',
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
      'token_access_type': 'offline',
      'redirect_uri': redirectUri,
    });

    final redirect = await _openBrowser(url, callbackScheme);
    if (redirect == null || redirect.isEmpty) return false;

    final code = Uri.parse(redirect).queryParameters['code'];
    if (code == null || code.isEmpty) return false;

    final tokens = await _exchangeCode(code, verifier);
    if (tokens.refreshToken == null || tokens.refreshToken!.isEmpty) {
      throw const FormatException('Dropbox did not return a refresh token. '
          'Check that token_access_type=offline was requested.');
    }
    await storage.write(_refreshTokenKey, tokens.refreshToken!);
    _accessToken = tokens.accessToken;
    _accessExpiry = tokens.expiresAt;
    return true;
  }

  Future<void> signOut() async {
    await storage.delete(_refreshTokenKey);
    _accessToken = null;
    _accessExpiry = null;
  }

  /// Returns a valid access token, refreshing transparently.
  Future<String> accessToken() async {
    if (_accessToken != null &&
        _accessExpiry != null &&
        DateTime.now()
            .isBefore(_accessExpiry!.subtract(const Duration(seconds: 30)))) {
      return _accessToken!;
    }
    final refresh = await storage.read(_refreshTokenKey);
    if (refresh == null || refresh.isEmpty) {
      throw StateError('Not signed in to Dropbox');
    }
    final tokens = await _refresh(refresh);
    _accessToken = tokens.accessToken;
    _accessExpiry = tokens.expiresAt;
    return tokens.accessToken;
  }

  Future<DropboxTokens> _exchangeCode(String code, String verifier) async {
    final res = await _http.post(
      Uri.parse(_tokenUrl),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'grant_type': 'authorization_code',
        'code': code,
        'client_id': appKey,
        'redirect_uri': redirectUri,
        'code_verifier': verifier,
      },
    );
    if (res.statusCode != 200) {
      throw Exception('Dropbox token exchange failed '
          '(${res.statusCode}): ${res.body}');
    }
    return DropboxTokens.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  Future<DropboxTokens> _refresh(String refreshToken) async {
    final res = await _http.post(
      Uri.parse(_tokenUrl),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
        'client_id': appKey,
      },
    );
    if (res.statusCode != 200) {
      throw Exception('Dropbox refresh failed (${res.statusCode})');
    }
    return DropboxTokens.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }
}
