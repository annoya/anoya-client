import 'dart:async';

import 'package:anoya/api/api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('a timeout closes the client before the server replies', (
    tester,
  ) async {
    final reply = Completer<http.Response>();
    final client = _TrackedClient((_) => reply.future);
    final request = http.runWithClient(
      ApiClient('panel.example').authConfig,
      () => client,
    );
    final timeout = expectLater(
      request,
      throwsA(isA<ApiException>().having((e) => e.code, 'code', 'timeout')),
    );
    await tester.pump(kHttpTimeout);
    await timeout;
    expect(client.closed, isTrue);
    reply.complete(http.Response('{}', 200));
    await tester.pump();
  });
}

class _TrackedClient extends MockClient {
  _TrackedClient(super.handler);
  bool closed = false;

  @override
  void close() {
    closed = true;
    super.close();
  }
}
