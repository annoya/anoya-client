import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/amnezia/amnezia_account.dart';
import 'package:anoya/core/json_file_store.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/on_demand.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/profiles/profile_store.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/features/home_widgets.dart';
import 'package:anoya/l10n/l10n.dart';
import 'package:anoya/state/vpn/on_demand_controller.dart';
import 'package:anoya/state/profiles/profiles_controller.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/state/vpn/session.dart';
import 'support/memory_secrets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const secure = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Directory tmp;
  late Completer<String?> key;

  void seed(Profile p) => memorySecrets['profiles'] = jsonEncode([p.toJson()]);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('vpn-connect');
    key = Completer<String?>();
    _QuietOnDemand.connectedCalls = 0;
    _QuietOnDemand.pauseGate = null;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp.path,
    );
    messenger.setMockMethodCallHandler(secure, (call) async {
      final name = (call.arguments as Map)['key'] as String?;
      if (call.method == 'read' &&
          (name?.startsWith('amnezia_key_') ?? false)) {
        return key.future;
      }
      return memorySecretsHandler(call);
    });
  });

  tearDown(() async {
    // Windows refuses to delete a file a store write still holds open.
    for (var i = 0; i < 200 && JsonFileStore.pending > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    messenger.setMockMethodCallHandler(secure, null);
    tmp.deleteSync(recursive: true);
  });

  Future<ProviderContainer> boot(
    _FakeCore core, {
    ProfilesController? controller,
    bool realOnDemand = false,
  }) async {
    final c = ProviderContainer(
      overrides: [
        vpnCoreProvider.overrideWithValue(core),
        if (controller != null)
          profilesControllerProvider.overrideWith(() => controller),
        if (!realOnDemand) onDemandProvider.overrideWith(_QuietOnDemand.new),
      ],
    );
    addTearDown(c.dispose);
    c.read(sessionProvider);
    while (c.read(profilesControllerProvider).loading) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return c;
  }

  final amnezia = Profile(
    id: 'p-amnezia',
    type: ProfileType.amnezia,
    name: 'Amnezia Premium',
    locations: [
      Location(
        id: amneziaLocationId('de', 'awg'),
        label: 'Germany',
        proxy: const {},
      ),
    ],
    amnezia: const AmneziaState(
      serviceType: 'amnezia-premium',
      serviceProtocol: 'awg',
      userCountryCode: 'ru',
    ),
  );

  final link = Profile(
    id: 'p-link',
    type: ProfileType.link,
    name: 'link',
    locations: [
      Location(
        id: 'l1',
        label: 'Germany',
        proxy: const {'type': 'vless', 'server': '1.1.1.1', 'port': 443},
      ),
    ],
  );

  Profile issued(String server) => amnezia.copyWith(
    locations: [
      Location(
        id: amnezia.locations.single.id,
        label: 'Germany',
        proxy: {'type': 'wireguard', 'server': server},
      ),
    ],
  );

  test('on-demand applies a newly issued server once', () async {
    seed(amnezia);
    final core = _FakeCore();
    final ctrl = _DelayedIssuance(issued('new.example'));
    final c = await boot(core, controller: ctrl, realOnDemand: true);
    final applying = c.read(onDemandProvider.notifier).setEnabled(true);
    await ctrl.requested.future;
    ctrl.reply.complete(issued('new.example'));
    await applying;

    expect(ctrl.requests, 1);
    expect(core.appliedLocations, [amnezia.locations.single.id]);
    expect(c.read(onDemandProvider).systemArmed, isTrue);
    expect(ctrl.state.selectedLocation!.proxy['server'], 'new.example');
  });

  test('on-demand follows a profile change during issuance', () async {
    memorySecrets['profiles'] = jsonEncode([amnezia.toJson(), link.toJson()]);
    final core = _FakeCore();
    final ctrl = _DelayedIssuance(issued('old.example'));
    final c = await boot(core, controller: ctrl, realOnDemand: true);
    final applying = c.read(onDemandProvider.notifier).setEnabled(true);
    await ctrl.requested.future;
    await ctrl.setActive(link.id);
    ctrl.reply.complete(issued('old.example'));
    await applying;

    expect(core.appliedLocations, ['l1']);
    expect(ctrl.state.active?.id, link.id);
    final saved = await ProfileStore.load();
    expect(saved.first.locations.single.proxy, isEmpty);
  });

  test('pausing during issuance cannot arm on-demand afterwards', () async {
    seed(amnezia);
    final core = _FakeCore();
    final ctrl = _DelayedIssuance(issued('old.example'));
    final c = await boot(core, controller: ctrl, realOnDemand: true);
    final onDemand = c.read(onDemandProvider.notifier);
    final applying = onDemand.setEnabled(true);
    await ctrl.requested.future;
    await onDemand.pause();
    ctrl.reply.complete(issued('old.example'));
    await applying;

    expect(core.appliedLocations, isEmpty);
    expect(c.read(onDemandProvider).systemArmed, isFalse);
    expect(ctrl.state.selectedLocation!.proxy, isEmpty);
  });

  test('a late system reply cannot undo an on-demand pause', () async {
    seed(link);
    final gate = Completer<void>();
    final core = _FakeCore()..onDemandGate = gate;
    final c = await boot(core, realOnDemand: true);
    final onDemand = c.read(onDemandProvider.notifier);
    final applying = onDemand.setEnabled(true);
    await core.applyingOnDemand.future;
    await onDemand.pause();
    gate.complete();
    await applying;

    final prefs = c.read(onDemandProvider);
    expect(prefs.paused, isTrue);
    expect(prefs.systemArmed, isFalse);
    expect(core.appliedLocations, ['l1']);
  });

  test('overlapping connects share one attempt and one tunnel start', () async {
    seed(link);
    final core = _FakeCore()..loadGate = Completer<void>();
    final c = await boot(core);
    final ctrl = c.read(profilesControllerProvider.notifier);
    final first = ctrl.connect();
    await core.loading.future;
    final second = ctrl.connect();
    expect(second, same(first));
    core.emit(VpnStatus.connecting);
    core.loadGate!.complete();
    await Future.wait([first, second]);
    expect(core.connects, 1);
  });

  test('a cancelled issuance cannot replace the original profile', () async {
    seed(amnezia);
    final core = _FakeCore();
    final ctrl = _DelayedIssuance(issued('new.example'));
    await boot(core, controller: ctrl);
    final first = ctrl.connect();
    await ctrl.requested.future;
    await ctrl.disconnect();
    ctrl.reply.complete(issued('old.example'));
    await first;

    expect(ctrl.state.selectedLocation!.proxy, isEmpty);
    expect((await ProfileStore.load()).single.locations.single.proxy, isEmpty);
    expect(core.loading.isCompleted, isFalse);
  });

  test(
    'a late cancelled issuance cannot overwrite a successful retry',
    () async {
      seed(amnezia);
      final core = _FakeCore();
      final ctrl = _DelayedIssuance(issued('new.example'));
      await boot(core, controller: ctrl);
      final first = ctrl.connect();
      await ctrl.requested.future;
      await ctrl.disconnect();
      final retry = ctrl.connect();
      await core.loading.future;
      core.emit(VpnStatus.connecting);
      await retry;
      ctrl.reply.complete(issued('old.example'));
      await first;

      expect(core.connects, 1);
      expect(ctrl.state.selectedLocation!.proxy['server'], 'new.example');
      final saved = (await ProfileStore.load()).single;
      expect(saved.locations.single.proxy['server'], 'new.example');
    },
  );

  test('a pending issuance cannot undo edits to the same profile', () async {
    seed(amnezia);
    final core = _FakeCore();
    final ctrl = _DelayedIssuance(issued('new.example'));
    await boot(core, controller: ctrl);
    final first = ctrl.connect();
    await ctrl.requested.future;
    await ctrl.setRefreshHours(amnezia.id, 12);
    ctrl.reply.complete(issued('old.example'));
    await first;

    expect(ctrl.state.active!.refreshHours, 12);
    expect((await ProfileStore.load()).single.refreshHours, 12);
    expect(ctrl.state.preparing, isFalse);
    expect(core.loading.isCompleted, isFalse);
  });

  test(
    'replacing a profile during load invalidates its prepared config',
    () async {
      seed(link);
      final core = _FakeCore()..loadGate = Completer<void>();
      final c = await boot(core);
      final ctrl = c.read(profilesControllerProvider.notifier);
      final start = ctrl.connect();
      await core.loading.future;
      await ctrl.setRefreshHours(link.id, 12);
      core.loadGate!.complete();
      await start;
      expect(core.connects, 0);
      expect(ctrl.state.preparing, isFalse);
      expect(ctrl.state.active!.refreshHours, 12);
    },
  );

  test('cancelling during load never starts the tunnel', () async {
    seed(link);
    final gate = Completer<void>();
    final core = _FakeCore()..loadGate = gate;
    final c = await boot(core);
    final ctrl = c.read(profilesControllerProvider.notifier);
    final attempt = ctrl.connect();
    await core.loading.future;
    await ctrl.disconnect();
    gate.complete();
    await attempt;
    expect(core.connects, 0);
    expect(core.disconnects, 0);
    expect(c.read(profilesControllerProvider).preparing, isFalse);
  });

  test('a slow on-demand save cannot delay stop past a new start', () async {
    seed(link);
    final core = _FakeCore();
    final c = await boot(core);
    final ctrl = c.read(profilesControllerProvider.notifier);
    final gate = Completer<void>();
    _QuietOnDemand.pauseGate = gate;
    final stopping = ctrl.disconnect();
    final stopsBeforeSave = core.disconnects;
    gate.complete();
    await stopping;
    expect(stopsBeforeSave, 1);
    expect(core.disconnects, 1);
  });

  test('a server still being issued already reads as connecting', () async {
    seed(amnezia);
    final core = _FakeCore();
    final c = await boot(core);

    final attempt = c.read(profilesControllerProvider.notifier).connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(c.read(profilesControllerProvider).preparing, isTrue);
    expect(
      c.read(sessionProvider).status,
      VpnStatus.connecting,
      reason: 'a silent button here is what looked like a lost tap',
    );
    expect(c.read(sessionProvider).busy, isTrue);

    key.complete(null);
    await attempt;
  });

  test('a second tap while issuing cancels instead of being lost', () async {
    seed(amnezia);
    final core = _FakeCore();
    final c = await boot(core);
    final ctrl = c.read(profilesControllerProvider.notifier);

    final first = ctrl.connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await ctrl.disconnect();

    expect(c.read(sessionProvider).status, VpnStatus.disconnected);

    key.complete(null);
    await first;

    expect(
      core.connects,
      0,
      reason: 'a cancelled start never reaches the tunnel',
    );
    expect(
      c.read(profilesControllerProvider).error,
      isNull,
      reason: 'what the cancelled attempt ran into is not news',
    );
    expect(core.disconnects, 0, reason: 'there was no tunnel to stop');
  });

  test('cancelling once the tunnel is asked for stops it for good', () async {
    seed(link);
    final core = _FakeCore();
    final c = await boot(core);
    final ctrl = c.read(profilesControllerProvider.notifier);

    final attempt = ctrl.connect();
    while (core.connects == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await ctrl.disconnect();
    await attempt;

    expect(core.disconnects, 1, reason: 'a requested tunnel has to be stopped');
    expect(
      _QuietOnDemand.connectedCalls,
      0,
      reason: 'a cancelled attempt must not re-arm on-demand behind the user',
    );
    expect(c.read(profilesControllerProvider).preparing, isFalse);
    expect(c.read(profilesControllerProvider).error, isNull);
  });

  testWidgets('the ring stays a button while connecting, and says Cancel', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ConnectButton(
            status: VpnStatus.connecting,
            onTap: () => taps++,
          ),
        ),
      ),
    );

    expect(find.text('Cancel'), findsOneWidget);
    await tester.tap(find.byType(ConnectButton));
    expect(taps, 1, reason: 'a hung connect has to be stoppable');
  });

  test('the hand-off to the tunnel does not blink back to idle', () async {
    seed(link);
    final core = _FakeCore(answerLate: true);
    final c = await boot(core);
    final seen = <VpnStatus>[];
    c.listen(sessionProvider.select((s) => s.status), (_, s) => seen.add(s));

    await c.read(profilesControllerProvider.notifier).connect();

    expect(core.connects, 1);
    expect(c.read(profilesControllerProvider).preparing, isFalse);
    expect(
      seen,
      isNot(contains(VpnStatus.disconnected)),
      reason: 'the system reports the tunnel a moment after start returns',
    );
    expect(c.read(sessionProvider).status, VpnStatus.connecting);
  });
}

class _DelayedIssuance extends ProfilesController {
  _DelayedIssuance(this.retry);
  final Profile retry;
  int requests = 0;
  final requested = Completer<void>();
  final reply = Completer<Profile>();

  @override
  Future<Profile> renewSelection(
    Profile p,
    String selection, {
    bool force = false,
  }) {
    requests++;
    if (p.type != ProfileType.amnezia || !p.locations.single.isPlaceholder) {
      return Future.value(p);
    }
    if (requested.isCompleted) return Future.value(retry);
    requested.complete();
    return reply.future;
  }
}

class _FakeCore extends VpnCore {
  _FakeCore({this.answerLate = false});

  final bool answerLate;
  final _status = StreamController<VpnStatus>.broadcast();
  VpnStatus _current = VpnStatus.disconnected;
  final loading = Completer<void>();
  Completer<void>? loadGate;
  final appliedLocations = <String?>[];
  final applyingOnDemand = Completer<void>();
  Completer<void>? onDemandGate;
  int connects = 0;
  int disconnects = 0;

  void emit(VpnStatus s) {
    _current = s;
    _status.add(s);
  }

  @override
  VpnStatus get status => _current;

  @override
  Stream<VpnStatus> statusStream() => _status.stream;

  @override
  Future<String> lastDisconnectError() async => '';

  @override
  Future<void> load(NormConfig config) async {
    if (!loading.isCompleted) loading.complete();
    await loadGate?.future;
  }

  @override
  Future<void> connect(String locationId) async {
    connects++;
    if (answerLate) {
      Timer(const Duration(milliseconds: 30), () => emit(VpnStatus.connecting));
    }
  }

  @override
  Future<void> disconnect() async => disconnects++;

  @override
  Future<void> reload(NormConfig config, String locationId) async {}

  @override
  Future<void> syncConfig(NormConfig config, String locationId) async {}

  @override
  Future<bool> applyOnDemand(
    OnDemandPrefs prefs, {
    NormConfig? config,
    String? locationId,
  }) async {
    appliedLocations.add(locationId);
    if (!applyingOnDemand.isCompleted) applyingOnDemand.complete();
    await onDemandGate?.future;
    return prefs.armed;
  }
}

class _QuietOnDemand extends OnDemandController {
  static int connectedCalls = 0;
  static Completer<void>? pauseGate;

  @override
  Future<void> pause() async => await pauseGate?.future;

  @override
  OnDemandPrefs build() => const OnDemandPrefs();

  @override
  Future<void> onConnected() async => connectedCalls++;
}
