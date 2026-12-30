import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/vpn/connection_check.dart';
import 'package:anoya/core/ds.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/on_demand.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/features/advanced_connection_screen.dart';
import 'package:anoya/features/dns_settings_screen.dart';
import 'package:anoya/state/vpn/connection_check_controller.dart';
import 'package:anoya/state/profiles/profiles_controller.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/l10n/l10n.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('vpn-connection-check');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    tmp.deleteSync(recursive: true);
  });

  Future<void> until(
    bool Function() done, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  ProviderContainer boot(_FakeCore core, {_DrivenProfiles? profiles}) {
    final c = ProviderContainer(
      overrides: [
        vpnCoreProvider.overrideWithValue(core),
        if (profiles != null)
          profilesControllerProvider.overrideWith(() => profiles),
      ],
    );
    addTearDown(c.dispose);
    c.read(connectionCheckProvider);
    return c;
  }

  group('what the engine answers', () {
    test('a delay is a pass, and it is kept', () {
      final r = ConnectionCheck.parse(
        'ms:143',
        at: DateTime.now(),
        via: 'Netherlands #2',
      );
      expect(r.passed, isTrue);
      expect(r.delayMs, 143);
      expect(r.via, 'Netherlands #2');
    });

    test('a refusal is turned into a sentence, not left as a code', () {
      final r = ConnectionCheck.parse(
        'err:the tunnel is not running',
        at: DateTime.now(),
      );
      expect(r.passed, isFalse);
      expect(r.failure, 'The tunnel is not running.');
    });

    test(
      'an answer we cannot read is a failure, never a zero-millisecond pass',
      () {
        expect(ConnectionCheck.parse('', at: DateTime.now()).passed, isFalse);
        expect(
          ConnectionCheck.parse('ms:', at: DateTime.now()).passed,
          isFalse,
        );
        expect(
          ConnectionCheck.parse('nonsense', at: DateTime.now()).failure,
          'nonsense.',
        );
      },
    );
  });

  group('when it runs', () {
    test(
      'a session coming up is the trigger, not the Connect button',
      () async {
        final core = _FakeCore(answer: 'ms:120');
        final c = boot(core);
        await Future<void>.delayed(Duration.zero);

        core.emit(VpnStatus.connected);
        await until(
          () => c.read(connectionCheckProvider).last != null,
          timeout: const Duration(seconds: 12),
        );

        expect(core.probes, 1);
        expect(c.read(connectionCheckProvider).last?.delayMs, 120);
      },
    );

    test('a measurement does not outlive the session it describes', () async {
      final core = _FakeCore(answer: 'ms:120');
      final c = boot(core);
      await Future<void>.delayed(Duration.zero);

      core.emit(VpnStatus.connected);
      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 12),
      );
      expect(c.read(connectionCheckProvider).last, isNotNull);

      core.emit(VpnStatus.disconnected);
      await until(
        () => c.read(connectionCheckProvider).last == null,
        timeout: const Duration(seconds: 2),
      );
      expect(
        c.read(connectionCheckProvider).last,
        isNull,
        reason: 'a green line under a dead tunnel is worse than no line',
      );
    });

    test(
      'a hot switch forgets the old verdict and asks about the new server',
      () async {
        final core = _FakeCore(answers: ['ms:120', 'ms:300']);
        final profiles = _DrivenProfiles();
        final c = boot(core, profiles: profiles);
        await Future<void>.delayed(Duration.zero);

        core.emit(VpnStatus.connected);
        await until(
          () => c.read(connectionCheckProvider).last != null,
          timeout: const Duration(seconds: 12),
        );
        expect(core.probes, 1);

        profiles.set(
          profiles.state.copyWith(selectedLocationId: 'b', switching: true),
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          c.read(connectionCheckProvider).last,
          isNull,
          reason:
              'a verdict about the previous server must not be shown under the new one',
        );

        profiles.set(profiles.state.copyWith(switching: false));
        await until(
          () => c.read(connectionCheckProvider).last != null,
          timeout: const Duration(seconds: 12),
        );
        expect(
          core.probes,
          2,
          reason: 'the end of the switch is a connect for this purpose',
        );
        expect(c.read(connectionCheckProvider).last?.delayMs, 300);
      },
    );

    test(
      'a check still in flight at a hot switch never reports on the new server',
      () async {
        final slow = Completer<void>();
        final core = _FakeCore(answers: ['ms:120', 'ms:300'], firstWaits: slow);
        final profiles = _DrivenProfiles();
        final c = boot(core, profiles: profiles);
        await Future<void>.delayed(Duration.zero);

        core.emit(VpnStatus.connected);
        await until(
          () => core.probes == 1,
          timeout: const Duration(seconds: 12),
        );

        profiles.set(
          profiles.state.copyWith(selectedLocationId: 'b', switching: true),
        );
        await Future<void>.delayed(Duration.zero);
        profiles.set(profiles.state.copyWith(switching: false));
        await until(
          () => c.read(connectionCheckProvider).last != null,
          timeout: const Duration(seconds: 12),
        );
        expect(c.read(connectionCheckProvider).last?.delayMs, 300);

        slow.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(
          c.read(connectionCheckProvider).last?.delayMs,
          300,
          reason: 'the late answer is about the server that was left',
        );
        expect(c.read(connectionCheckProvider).running, isFalse);
      },
    );

    test('switched off, nothing is sent to anybody', () async {
      final core = _FakeCore(answer: 'ms:120');
      final c = boot(core);
      await c.read(connectionCheckProvider.notifier).setEnabled(false);

      core.emit(VpnStatus.connected);
      await until(() => core.probes > 0, timeout: const Duration(seconds: 5));

      expect(core.probes, 0);
      expect(c.read(connectionCheckProvider).last, isNull);
    });

    test(
      'switching it off reaches the running tunnel, whose watchdog probes too',
      () async {
        final core = _FakeCore(answer: 'ms:120');
        final profiles = _DrivenProfiles();
        final c = boot(core, profiles: profiles);
        final check = c.read(connectionCheckProvider.notifier);

        await check.setEnabled(false);
        expect(profiles.reapplied, 1);
        await check.setEnabled(false);
        expect(profiles.reapplied, 1, reason: 'nothing changed');
        await check.setTimeout(9);
        expect(profiles.reapplied, 2);
      },
    );

    test('the button still probes with the check switched off', () async {
      final core = _FakeCore(answer: 'ms:88');
      final c = boot(core);
      await c.read(connectionCheckProvider.notifier).setEnabled(false);

      final result = await c.read(connectionCheckProvider.notifier).run();

      expect(result.delayMs, 88);
      expect(core.probes, 1);
    });

    test('a failure is a result, not an exception', () async {
      final core = _FakeCore(answer: 'err:context deadline exceeded');
      final c = boot(core);

      final result = await c.read(connectionCheckProvider.notifier).run();

      expect(result.passed, isFalse);
      expect(
        c.read(connectionCheckProvider).last?.failure,
        'The server did not answer in time.',
      );
    });

    test('the settings the user chose are the ones sent', () async {
      final core = _FakeCore(answer: 'ms:10');
      final c = boot(core);
      final ctrl = c.read(connectionCheckProvider.notifier);
      await ctrl.setUrl('https://example.com/ping');
      await ctrl.setTimeout(15);

      await ctrl.run();

      expect(core.lastUrl, 'https://example.com/ping');
      expect(core.lastTimeout, const Duration(seconds: 15));
    });
  });

  group('the check nobody had to send', () {
    test('traffic that already came back is the answer', () async {
      final core = _FakeCore(answers: ['ms:120'], bytes: '4096:65536');
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 12),
      );

      expect(core.probes, 0, reason: 'nothing needed asking');
      final last = c.read(connectionCheckProvider).last!;
      expect(last.passed, isTrue);
      expect(last.observed, isTrue);
      expect(
        last.delayMs,
        isNull,
        reason: 'we measured nothing, so we claim nothing',
      );
    });

    test('bytes only counted when something came back', () async {
      final core = _FakeCore(answers: ['ms:120'], bytes: '4096:0');
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 12),
      );

      expect(core.probes, 1);
      expect(c.read(connectionCheckProvider).last!.observed, isFalse);
    });

    test('the button always asks, whatever the counters say', () async {
      final core = _FakeCore(answers: ['ms:77'], bytes: '4096:65536');
      final c = boot(core);

      final result = await c.read(connectionCheckProvider.notifier).run();

      expect(core.probes, 1);
      expect(result.delayMs, 77);
    });
  });

  group('a tunnel that is still coming up', () {
    test('the first no is not the answer', () async {
      final core = _FakeCore(
        answers: ['err:context deadline exceeded', 'ms:180'],
      );
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 12),
      );

      expect(core.probes, 2);
      expect(
        c.read(connectionCheckProvider).last!.passed,
        isTrue,
        reason: 'the server was working; only the handshake was not ready',
      );
    });

    test('a failure that never recovers is still reported', () async {
      final core = _FakeCore(answers: ['err:EOF']);
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 20),
      );

      expect(core.probes, kCheckAttempts);
      expect(c.read(connectionCheckProvider).last!.passed, isFalse);
    });

    test('nothing is published until the sequence has a verdict', () async {
      final core = _FakeCore(
        answers: ['err:context deadline exceeded', 'ms:180'],
      );
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(() => core.probes == 1, timeout: const Duration(seconds: 12));
      expect(c.read(connectionCheckProvider).last, isNull);

      await until(
        () => c.read(connectionCheckProvider).last != null,
        timeout: const Duration(seconds: 12),
      );
      expect(c.read(connectionCheckProvider).last!.passed, isTrue);
    });

    test('a session that ends mid-sequence gets no verdict at all', () async {
      final core = _FakeCore(answers: ['err:context deadline exceeded']);
      final c = boot(core);

      core.emit(VpnStatus.connected);
      await until(() => core.probes == 1, timeout: const Duration(seconds: 12));
      core.emit(VpnStatus.disconnected);
      await Future<void>.delayed(const Duration(seconds: 5));

      expect(
        c.read(connectionCheckProvider).last,
        isNull,
        reason: 'a verdict about a tunnel that no longer exists is noise',
      );
    });
  });

  group('what a failure reads like', () {
    test('the dial chain becomes a sentence about the server', () {
      const awg =
          'connect failed: dial tcp 172.253.144.94:443: context deadline exceeded\n'
          'connect failed: dial tcp [2404:6800:4003:c02::5e]:443: network is unreachable';
      expect(describeProbeFailure(awg), 'The server did not answer in time.');
      expect(
        describeProbeFailure(
          'Head "https://www.gstatic.com/generate_204": EOF',
        ),
        'The server closed the connection.',
      );
    });

    test('a failure we have never seen is quoted, not guessed at', () {
      expect(
        describeProbeFailure('connect failed: something new'),
        'something new.',
      );
    });
  });

  group('the screen', () {
    // The prefs file read never completes inside the fake async zone.
    Future<ProviderContainer> pump(
      WidgetTester tester,
      _FakeCore core, {
      Widget home = const AdvancedConnectionScreen(),
    }) async {
      final container = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(container.dispose);
      await tester.runAsync(() async {
        container.read(connectionCheckProvider);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: buildAppTheme(Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: home,
          ),
        ),
      );
      await tester.pump();
      return container;
    }

    testWidgets('a probe cannot be asked for with nothing running', (
      tester,
    ) async {
      final core = _FakeCore(answer: 'ms:120');
      await pump(tester, core);
      await tester.pump();

      final button = tester.widget<DsButton>(
        find.widgetWithText(DsButton, 'Test now'),
      );
      expect(button.onPressed, isNull);
      expect(find.textContaining('the tunnel has to be up'), findsOneWidget);
    });

    testWidgets('an address that will not do is refused while it can still be '
        'corrected', (tester) async {
      await pump(tester, _FakeCore(answer: 'ms:120'));
      await tester.pump();

      await tester.ensureVisible(find.text('Test URL'));
      await tester.tap(find.text('Test URL'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'ftp://example.com/204');
      await tester.pump();

      expect(
        find.text('Enter an http:// or https:// address.'),
        findsOneWidget,
      );
      final save = tester.widget<DsDialogAction>(
        find.widgetWithText(DsDialogAction, 'Save'),
      );
      expect(save.onPressed, isNull);
      expect(find.text('ftp://example.com/204'), findsOneWidget);
    });

    testWidgets('the answer stays on the screen as a line to compare with', (
      tester,
    ) async {
      final core = _FakeCore(answer: 'ms:143');
      core.emit(VpnStatus.connected);
      await pump(tester, core);
      await tester.pump();

      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(DsButton, 'Test now'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(find.text('Answered in 143 ms'), findsOneWidget);
      expect(find.text('Last check'), findsOneWidget);
    });

    testWidgets('a failure says where the fault is not', (tester) async {
      final core = _FakeCore(answer: 'err:context deadline exceeded');
      core.emit(VpnStatus.connected);
      await pump(tester, core);
      await tester.pump();

      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(DsButton, 'Test now'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();

      expect(find.text('No answer'), findsOneWidget);
      expect(
        find.textContaining('the server or the network beyond it'),
        findsOneWidget,
      );
    });

    testWidgets('where the tunnel is ours, DNS protection is offered off', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await pump(
          tester,
          _FakeCore(answer: 'ms:120'),
          home: const DnsSettingsScreen(),
        );
        expect(find.text('DNS protection'), findsOneWidget);
        expect(find.textContaining('corporate networks'), findsNothing);
        await tester.ensureVisible(find.text('Protection'));
        await tester.pump();
        await tester.tap(find.text('Protection'));
        await tester.pumpAndSettle();
        expect(find.textContaining('corporate networks'), findsOneWidget);
        await tester.tap(find.text('Got it'));
        await tester.pumpAndSettle();
        expect(find.textContaining('corporate networks'), findsNothing);
        expect(
          tester.widgetList<DsToggle>(find.byType(DsToggle)).first.value,
          isFalse,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('DNS protection cannot be switched while the VPN is on', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final core = _FakeCore(answer: 'ms:120');
        core.emit(VpnStatus.connected);
        final container = await pump(
          tester,
          core,
          home: const DnsSettingsScreen(),
        );
        await tester.pump();

        expect(find.text('Turn the VPN off to change this'), findsOneWidget);
        await tester.ensureVisible(find.text('DNS protection'));
        await tester.pump();
        await tester.runAsync(() async {
          await tester.tap(find.text('DNS protection'));
          await tester.tap(find.byType(DsToggle).first, warnIfMissed: false);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        expect(container.read(routingPrefsProvider).dnsProtection, isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets(
      'where the system routes DNS itself, there is nothing to offer',
      (tester) async {
        await pump(
          tester,
          _FakeCore(answer: 'ms:120'),
          home: const DnsSettingsScreen(),
        );
        expect(find.text('DNS protection'), findsNothing);
        expect(find.text('Protection'), findsNothing);
      },
    );
  });
}

class _FakeCore extends VpnCore {
  _FakeCore({
    String? answer,
    List<String>? answers,
    this.bytes = '0:0',
    this.firstWaits,
  }) : answers = answers ?? [answer ?? 'ms:1'];

  final Completer<void>? firstWaits;

  final String bytes;

  final List<String> answers;
  final _status = StreamController<VpnStatus>.broadcast();
  VpnStatus _current = VpnStatus.disconnected;

  int probes = 0;
  String lastUrl = '';
  Duration lastTimeout = Duration.zero;

  void emit(VpnStatus s) {
    _current = s;
    _status.add(s);
  }

  @override
  Future<String> urlTest(String url, Duration timeout) async {
    lastUrl = url;
    lastTimeout = timeout;
    final answer =
        answers[probes < answers.length ? probes : answers.length - 1];
    probes++;
    if (probes == 1) await firstWaits?.future;
    return answer;
  }

  @override
  Future<String> proxyBytes() async => bytes;

  @override
  VpnStatus get status => _current;

  @override
  Stream<VpnStatus> statusStream() => _status.stream;

  @override
  Future<void> load(NormConfig config) async {}

  @override
  Future<void> connect(String locationId) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<bool> applyOnDemand(
    OnDemandPrefs prefs, {
    NormConfig? config,
    String? locationId,
  }) async => false;
}

class _DrivenProfiles extends ProfilesController {
  @override
  ProfilesState build() {
    final p = Profile(
      id: 'p',
      type: ProfileType.subscription,
      name: 'p',
      locations: [
        Location(
          id: 'a',
          label: 'A',
          proxy: {'type': 'vless', 'server': '1.1.1.1'},
        ),
        Location(
          id: 'b',
          label: 'B',
          proxy: {'type': 'vless', 'server': '2.2.2.2'},
        ),
      ],
    );
    return ProfilesState(profiles: [p], activeId: 'p', selectedLocationId: 'a');
  }

  int reapplied = 0;

  @override
  Future<void> reapplyTunnelConfig() async => reapplied++;

  void set(ProfilesState s) => state = s;
}
