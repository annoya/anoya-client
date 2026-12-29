import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/state/profiles/profile_polling.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Profile? active;
  late ProfilePolling polling;
  late List<String> refreshed;

  Profile subscription(String id, {DateTime? refreshedAt}) => Profile(
    id: id,
    name: id,
    type: ProfileType.subscription,
    subscriptionUrl: 'https://feed.example/$id',
    locations: [],
    refreshedAt: refreshedAt,
  );

  void start(WidgetTester tester) {
    refreshed = [];
    active = subscription('a');
    polling = ProfilePolling(
      activeProfile: () => active,
      refreshActive: () async {
        refreshed.add(active!.id);
      },
      now: tester.binding.clock.now,
    )..start();
  }

  testWidgets('each tick checks the current profile and its refresh interval', (
    tester,
  ) async {
    start(tester);
    active = subscription('a', refreshedAt: tester.binding.clock.now());
    await tester.pump(const Duration(minutes: 55));
    expect(refreshed, isEmpty);
    await tester.pump(const Duration(minutes: 5));
    expect(refreshed, ['a']);
    active = Profile(
      id: 'link',
      type: ProfileType.link,
      name: 'Link',
      locations: [],
    );
    await tester.pump(const Duration(minutes: 5));
    active = subscription('b');
    await tester.pump(const Duration(minutes: 5));
    expect(refreshed, ['a', 'b']);
    polling.dispose();
  });

  testWidgets('repeated deferrals share the original one-minute deadline', (
    tester,
  ) async {
    start(tester);
    bool defer() => polling.deferIfNeeded(stillCurrent: () => true);
    expect(defer(), isFalse);
    polling.markApplied();
    expect(defer(), isTrue);
    await tester.pump(const Duration(seconds: 40));
    expect(defer(), isTrue);
    await tester.pump(const Duration(seconds: 19));
    expect(refreshed, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(refreshed, ['a']);
    expect(defer(), isFalse);
    polling.dispose();
  });

  testWidgets('a deferred refresh rechecks its target and can be cancelled', (
    tester,
  ) async {
    start(tester);
    polling.markApplied();
    polling.deferIfNeeded(stillCurrent: () => active?.id == 'a');
    active = subscription('b');
    await tester.pump(const Duration(minutes: 1));
    expect(refreshed, isEmpty);
    polling.markApplied();
    polling.deferIfNeeded(stillCurrent: () => true);
    polling.cancelDeferred();
    await tester.pump(const Duration(minutes: 1));
    expect(refreshed, isEmpty);
    polling.markApplied();
    polling.deferIfNeeded(stillCurrent: () => true);
    polling.dispose();
    await tester.pump(const Duration(minutes: 5));
    expect(refreshed, isEmpty);
  });
}
