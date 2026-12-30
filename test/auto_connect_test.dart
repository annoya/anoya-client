import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/json_file_store.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/on_demand.dart';
import 'package:anoya/core/platform_support.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/core/win_login_item.dart';
import 'package:anoya/features/settings_screen.dart';
import 'package:anoya/state/vpn/auto_connect_controller.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/l10n/l10n.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('vpn-auto-connect');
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
    debugDefaultTargetPlatformOverride = null;
    tmp.deleteSync(recursive: true);
  });

  Future<void> settle() async {
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('the sign-in entry starts the app in the tray, whatever its path', () {
    expect(
      loginCommand(r'C:\Program Files\Anoya\Anoya.exe'),
      r'"C:\Program Files\Anoya\Anoya.exe" --hidden',
    );
  });

  group('the setting', () {
    test('is off until somebody turns it on', () async {
      final core = _FakeCore();
      final c = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(c.dispose);

      expect(c.read(autoConnectProvider), isFalse);
      await settle();
      expect(
        core.autoConnect,
        isFalse,
        reason:
            'a fresh install tells the service nothing new, but tells it truthfully',
      );
    });

    test('reaches the service, and survives a restart of the app', () async {
      final core = _FakeCore();
      final first = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      await first.read(autoConnectProvider.notifier).set(true);
      expect(core.autoConnect, isTrue);
      first.dispose();

      core.autoConnect = false;
      final second = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(second.dispose);
      second.read(autoConnectProvider);
      await settle();

      expect(second.read(autoConnectProvider), isTrue);
      expect(core.autoConnect, isTrue);
    });

    test('a slow enable cannot overtake a later disable', () async {
      final core = _SlowCore();
      final c = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(c.dispose);
      final controller = c.read(autoConnectProvider.notifier);
      final enable = controller.set(true);
      await core.started.future;
      final saved = JsonFileStore.saved.firstWhere(
        (f) => f == 'auto_connect.json',
      );
      final disable = controller.set(false);
      await saved;
      await pumpEventQueue();
      expect(c.read(autoConnectProvider), isFalse);
      core.release.complete();
      await Future.wait([enable, disable]);
      expect(core.autoConnect, isFalse);
    });

    test('turning it off is pushed too, not just forgotten locally', () async {
      final core = _FakeCore();
      final c = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(c.dispose);

      await c.read(autoConnectProvider.notifier).set(true);
      await c.read(autoConnectProvider.notifier).set(false);

      expect(core.autoConnect, isFalse);
      expect(c.read(autoConnectProvider), isFalse);
    });
  });

  group('where the switch appears', () {
    testWidgets('on Windows, in the connection section', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(supportsBootAutoConnect, isTrue);

      await _pumpSettings(tester);

      expect(find.text('Auto-connect'), findsOneWidget);
      expect(find.text('Connect when the computer starts'), findsOneWidget);
      expect(find.text('On demand'), findsNothing);
      expect(find.text('Always-on VPN'), findsNothing);
      // testWidgets checks leaked debug variables before tearDown runs.
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('nowhere else', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await _pumpSettings(tester);

      expect(find.text('Auto-connect'), findsNothing);
      expect(find.text('On demand'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}

Future<void> _pumpSettings(WidgetTester tester) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [vpnCoreProvider.overrideWithValue(_FakeCore())],
      child: MaterialApp(
        theme: buildAppTheme(Brightness.light),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SettingsScreen(),
      ),
    ),
  );
  await tester.pump();
}

class _SlowCore extends _FakeCore {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> setAutoConnect(bool enabled) async {
    if (enabled) {
      started.complete();
      await release.future;
    }
    await super.setAutoConnect(enabled);
  }
}

class _FakeCore extends VpnCore {
  bool autoConnect = false;

  @override
  Future<void> setAutoConnect(bool enabled) async => autoConnect = enabled;

  @override
  VpnStatus get status => VpnStatus.disconnected;

  @override
  Stream<VpnStatus> statusStream() => const Stream.empty();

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
