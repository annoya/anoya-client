import 'dart:async';
import 'dart:convert';

import 'package:anoya/api/api_client.dart';
import 'package:anoya/core/oidc_login.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('crossingthestreams.io/flutter_appauth');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final provider = AuthProvider(
    id: 1,
    name: 'SSO',
    issuer: 'https://id.example.org/realm',
    clientId: 'vpn',
  );

  String token(String nonce) {
    final payload = base64Url
        .encode(utf8.encode(jsonEncode({'nonce': nonce})))
        .replaceAll('=', '');
    return 'header.$payload.signature';
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'each sign-in binds its ID token to a fresh public-client request',
    () async {
      final requests = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'authorizeAndExchangeCode');
        final args = call.arguments as Map;
        requests.add(args);
        return {'idToken': token(args['nonce']), 'accessToken': 'other'};
      });
      for (var i = 0; i < 2; i++) {
        final result = await obtainOidcIdToken(provider);
        final args = requests.last;
        expect(args['issuer'], provider.issuer);
        expect(args['clientId'], provider.clientId);
        expect(args['clientSecret'], isNull);
        expect(args['redirectUrl'], 'vpnclient://auth');
        expect(args['scopes'], ['openid', 'email', 'profile']);
        expect(args['nonce'], isNotEmpty);
        expect(result, token(args['nonce']));
      }
      expect(requests.first['nonce'], isNot(requests.last['nonce']));
    },
  );

  test('an insecure issuer never opens the browser', () async {
    var called = false;
    messenger.setMockMethodCallHandler(channel, (_) async {
      called = true;
      return {};
    });
    final invalid = AuthProvider(
      id: 1,
      name: 'SSO',
      issuer: 'http://id.example.org',
      clientId: 'vpn',
    );
    await expectLater(
      obtainOidcIdToken(invalid),
      throwsA(isA<OidcException>()),
    );
    expect(called, isFalse);
  });

  test('missing, malformed and unrelated tokens are rejected', () async {
    for (final value in [
      null,
      '',
      'bad',
      'header.e30.signature',
      token('another'),
    ]) {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => {'idToken': value},
      );
      await expectLater(
        obtainOidcIdToken(provider),
        throwsA(isA<OidcException>()),
      );
    }
  });

  test(
    'cancellation is silent and a later platform failure hides details',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(
          code: 'cancelled',
          details: {'user_did_cancel': 'true'},
        );
      });
      await expectLater(
        obtainOidcIdToken(provider),
        throwsA(isA<OidcCancelled>()),
      );
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(code: 'error', message: 'private-response');
      });
      await expectLater(
        obtainOidcIdToken(provider),
        throwsA(
          allOf(
            isA<OidcException>().having(
              (e) => e.message,
              'message',
              isNot(contains('private-response')),
            ),
            isNot(isA<OidcCancelled>()),
          ),
        ),
      );
    },
  );

  test(
    'a second sign-in cannot take over a pending browser callback',
    () async {
      final resume = Completer<void>();
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls++;
        await resume.future;
        return {'idToken': token(call.arguments['nonce'])};
      });
      final first = obtainOidcIdToken(provider);
      await expectLater(
        obtainOidcIdToken(provider),
        throwsA(isA<OidcCancelled>()),
      );
      resume.complete();
      expect(await first, isNotEmpty);
      expect(calls, 1);
    },
  );
}
