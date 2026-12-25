import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:uuid/uuid.dart';

import '../api/api_client.dart';

class OidcException implements Exception {
  OidcException(this.message);
  final String message;
  @override
  String toString() => message;
}

class OidcCancelled extends OidcException {
  OidcCancelled() : super('Sign-in was cancelled.');
}

const _redirectUri = 'vpnclient://auth';

bool _signingIn = false;

Future<String> obtainOidcIdToken(AuthProvider provider) async {
  if (_signingIn) throw OidcCancelled();
  final issuer = Uri.tryParse(provider.issuer);
  if (issuer == null ||
      issuer.scheme != 'https' ||
      issuer.host.isEmpty ||
      issuer.userInfo.isNotEmpty ||
      issuer.hasQuery ||
      issuer.hasFragment ||
      provider.clientId.trim().isEmpty) {
    throw OidcException('Invalid identity provider configuration.');
  }

  _signingIn = true;
  try {
    final nonce = const Uuid().v4();
    final response = await const FlutterAppAuth().authorizeAndExchangeCode(
      AuthorizationTokenRequest(
        provider.clientId,
        _redirectUri,
        issuer: provider.issuer,
        scopes: const ['openid', 'email', 'profile'],
        nonce: nonce,
      ),
    );
    final token = response.idToken;
    if (token == null || token.isEmpty) {
      throw OidcException('Provider did not return an ID token.');
    }
    if (_idTokenNonce(token) != nonce) {
      throw OidcException('ID token does not match this sign-in attempt.');
    }
    return token;
  } on FlutterAppAuthUserCancelledException {
    throw OidcCancelled();
  } on MissingPluginException {
    throw OidcException('Sign in with SSO is not available in this build.');
  } on PlatformException {
    throw OidcException('Identity provider sign-in failed.');
  } finally {
    _signingIn = false;
  }
}

String? _idTokenNonce(String idToken) {
  try {
    final parts = idToken.split('.');
    if (parts.length != 3) return null;
    final payload = utf8.decode(
      base64Url.decode(base64Url.normalize(parts[1])),
    );
    return (jsonDecode(payload) as Map<String, dynamic>)['nonce'] as String?;
  } catch (_) {
    return null;
  }
}
