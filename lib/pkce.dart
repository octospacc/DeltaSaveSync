import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Helpers for the OAuth 2.0 Proof Key for Code Exchange (PKCE) flow.
///
/// Verifiers are 64 characters from the RFC 7636 unreserved set; the
/// challenge is `base64url(sha256(verifier))` with `=` padding stripped.
class Pkce {
  static const _chars =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  static String generateVerifier({Random? random}) {
    final rng = random ?? Random.secure();
    return List.generate(64, (_) => _chars[rng.nextInt(_chars.length)]).join();
  }

  static String challenge(String verifier) {
    final digest = sha256.convert(utf8.encode(verifier));
    return base64Url.encode(digest.bytes).replaceAll('=', '');
  }
}