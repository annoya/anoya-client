import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/app_version.dart';
import 'core/ds.dart';
import 'core/log.dart';
import 'core/platform_support.dart';
import 'core/secret_store.dart';
import 'core/theme.dart';
import 'core/ui.dart';
import 'l10n/l10n.dart';
import 'features/home_screen.dart';
import 'state/cloud_sync_controller.dart';
import 'state/desktop_notices.dart';
import 'state/launch_action.dart';
import 'state/menu_bar_controller.dart';
import 'state/profiles/profiles_controller.dart';
import 'state/providers.dart';
import 'state/vpn/session.dart';

class VpnApp extends ConsumerStatefulWidget {
  const VpnApp({super.key});

  @override
  ConsumerState<VpnApp> createState() => _VpnAppState();
}

class _VpnAppState extends ConsumerState<VpnApp> {
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  late final AppLifecycleListener _lifecycle;
  String _lastDisconnect = '';

  @override
  void initState() {
    super.initState();
    ref.read(menuBarProvider);
    if (Platform.isWindows || Platform.isLinux) {
      ref.read(desktopNoticesProvider);
    }
    ref.read(cloudSyncProvider);
    SecretStore.instance.usingFile.addListener(_secretsInFile);
    _lifecycle = AppLifecycleListener(onResume: _resumed);
    _checkLaunch();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    SecretStore.instance.usingFile.removeListener(_secretsInFile);
    super.dispose();
  }

  void _resumed() {
    ref.read(tunnelSessionProvider.notifier).refreshClock();
    _checkLaunch();
  }

  void _checkLaunch() {
    _logLastDisconnect();
    ref.read(launchActionProvider.notifier).check();
  }

  Future<void> _logLastDisconnect() async {
    final reason = await ref.read(vpnCoreProvider).lastDisconnectError();
    if (!mounted || reason.isEmpty || reason == _lastDisconnect) return;
    _lastDisconnect = reason;
    Log.i('the system reports the last disconnect as: $reason');
  }

  void _secretsInFile() {
    final messenger = _messenger.currentState;
    if (!SecretStore.instance.usingFile.value || messenger == null) return;
    showToastWith(messenger, L10n.current.secretsInFileNotice);
  }

  @override
  Widget build(BuildContext context) {
    final loading = ref.watch(
      profilesControllerProvider.select((s) => s.loading),
    );
    final prefs = ref.watch(appPrefsProvider);

    ref.listen(profilesControllerProvider.select((s) => s.hasProfiles), (
      had,
      has,
    ) {
      if (had == true && has == false) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final nav = _navigator.currentState;
          if (nav != null && nav.canPop()) nav.popUntil((r) => r.isFirst);
        });
      }
    });

    L10n.current = lookupAppLocalizations(prefs.language.locale);

    return MaterialApp(
      title: kAppName,
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigator,
      scaffoldMessengerKey: _messenger,
      scrollBehavior: const AppScrollBehavior(),
      builder: (context, child) => DismissKeyboardOnTapOutside(
        child: isTv
            ? ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: Padding(padding: kTvSafeArea, child: child),
              )
            : child!,
      ),
      theme: buildAppTheme(Brightness.light),
      darkTheme: buildAppTheme(Brightness.dark),
      themeMode: prefs.themeMode,
      locale: prefs.language.locale,
      home: loading
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : const HomeScreen(),
    );
  }
}
