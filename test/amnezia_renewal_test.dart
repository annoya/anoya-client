import 'dart:async';

import 'package:anoya/core/amnezia/amnezia_renewal.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final profile = Profile(
    id: 'am',
    type: ProfileType.amnezia,
    name: 'Amnezia',
    locations: [],
  );
  late AmneziaRenewal renewal;
  late List<Completer<void>> requests;
  late int due;

  setUp(() {
    due = 0;
    requests = [];
    renewal = AmneziaRenewal(
      onDue: () async {
        due++;
      },
      apply: (_, _) {
        final request = Completer<void>();
        requests.add(request);
        return request.future;
      },
    );
  });

  tearDown(() => renewal.dispose());

  testWidgets('a new expiry replaces the previous five-minute warning', (
    tester,
  ) async {
    final now = DateTime.now();
    renewal.schedule(now.add(const Duration(minutes: 6)));
    renewal.schedule(now.add(const Duration(minutes: 7)));
    await tester.pump(const Duration(seconds: 119));
    expect(due, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(due, 1);
    renewal.schedule(now);
    renewal.schedule(null);
    await tester.pump(const Duration(minutes: 1));
    expect(due, 1);
  });

  testWidgets('a failed renewal retries one minute after the failure', (
    tester,
  ) async {
    renewal.schedule(DateTime.now());
    final result = renewal.renew(profile, 'a');
    await tester.pump(const Duration(seconds: 30));
    final failed = expectLater(result, throwsStateError);
    requests.single.completeError(StateError('refused'));
    await failed;
    await tester.pump(const Duration(seconds: 59));
    expect(due, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(due, 1);
  });

  testWidgets(
    'a late completion cannot clear a newer selection or restart a disposed timer',
    (tester) async {
      renewal.schedule(DateTime.now());
      final first = renewal.renew(profile, 'a');
      final second = renewal.renew(profile, 'b');
      requests.first.complete();
      await first;
      final repeated = renewal.renew(profile, 'b');
      expect(requests, hasLength(2));
      renewal.dispose();
      requests.last.complete();
      await Future.wait([second, repeated]);
      await tester.pump(const Duration(minutes: 2));
      expect(due, 0);
    },
  );
}
