import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anoya/core/ds.dart';
import 'package:anoya/core/favorites.dart';
import 'package:anoya/state/favorites_controller.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/on_demand.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/features/home_screen.dart';
import 'package:anoya/core/cat_sprite.dart';
import 'package:anoya/features/start_screen.dart';
import 'package:anoya/state/vpn/on_demand_controller.dart';
import 'package:anoya/state/profiles/profiles_controller.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/l10n/l10n.dart';

import 'support/ds_finders.dart';

void main() {
  Profile profile(String id, String name) => Profile(
    id: id,
    type: ProfileType.link,
    name: name,
    locations: [
      Location(
        id: '$id-l',
        label: 'Germany',
        proxy: {'type': 'vless', 'server': '94.159.101.110'},
      ),
    ],
  );

  Profile withGroups() => Profile(
    id: 'sub',
    type: ProfileType.subscription,
    name: 'Remnawave',
    subscriptionUrl: 'https://sub.example/t',
    locations: [
      for (var i = 1; i <= 3; i++)
        Location(
          id: 's$i',
          label: 'VLESS Reality $i',
          proxy: {'type': 'vless', 'server': '10.0.0.$i'},
        ),
    ],
    groups: const [
      ProxyGroup(
        name: '⚡️ Fastest',
        type: 'url-test',
        members: ['s1', 's2', 's3'],
        intervalSeconds: 300,
        tolerance: 150,
      ),
      ProxyGroup(
        name: '🛟 Failover',
        type: 'fallback',
        members: ['s1', 's2', 's3'],
      ),
    ],
  );

  Future<void> pump(
    WidgetTester tester,
    List<Profile> profiles, {
    Size size = const Size(390, 844),
    Locale? locale,
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vpnCoreProvider.overrideWithValue(_IdleCore()),
          onDemandProvider.overrideWith(_QuietOnDemand.new),
          favoritesProvider.overrideWith(_NoFavorites.new),
          profilesControllerProvider.overrideWith(
            () => _FixedProfiles(profiles),
          ),
        ],
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: locale,
          home: const HomeScreen(),
        ),
      ),
    );
    await tester.pump();
  }

  Finder inConfigCard(Glyph glyph) => find.descendant(
    of: find.widgetWithText(DsCard, 'backup.single'),
    matching: findGlyph(glyph),
  );

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('Home builds in $locale, nav bar included', (tester) async {
      await pump(tester, [profile('p1', 'backup.single')], locale: locale);

      final l10n = lookupAppLocalizations(locale);
      expect(find.byTooltip(l10n.homeAddConfiguration), findsOneWidget);
      expect(find.byTooltip(l10n.commonSettings), findsOneWidget);
    });
  }

  testWidgets(
    'a single configuration is still shown, with a gear but no chevron',
    (tester) async {
      await pump(tester, [profile('p1', 'backup.single')]);

      expect(find.text('backup.single'), findsOneWidget);
      expect(inConfigCard(Glyph.settings), findsOneWidget);
      expect(
        inConfigCard(Glyph.chevronDown),
        findsNothing,
        reason: 'nothing to pick between',
      );
    },
  );

  testWidgets('a second configuration adds the picker chevron', (tester) async {
    await pump(tester, [profile('p1', 'backup.single'), profile('p2', 'work')]);

    expect(inConfigCard(Glyph.settings), findsOneWidget);
    expect(inConfigCard(Glyph.chevronDown), findsOneWidget);
  });

  testWidgets('the pickers sit at the bottom, the cat above them', (
    tester,
  ) async {
    await pump(tester, [profile('p1', 'backup.single')]);

    final screen = tester.getSize(find.byType(MaterialApp));
    final serverRow = tester.getRect(find.widgetWithText(DsCard, 'Germany'));
    expect(
      screen.height - serverRow.bottom,
      lessThan(12),
      reason: 'the last card hugs the bottom edge (8 under the card stack)',
    );

    expect(
      tester.getRect(find.text('Connect')).bottom,
      lessThan(serverRow.top),
    );
  });
  testWidgets('a short, wide screen puts the cat beside the cards', (
    tester,
  ) async {
    await pump(tester, [
      profile('p1', 'backup.single'),
    ], size: const Size(864, 486));

    final button = tester.getRect(find.text('Connect'));
    final serverRow = tester.getRect(find.widgetWithText(DsCard, 'Germany'));
    expect(button.right, lessThan(serverRow.left));
    expect(
      tester.getRect(find.byType(CatStage)).bottom,
      lessThan(486),
      reason: 'the phone column would push the cat off a TV',
    );
  });

  testWidgets('a subscription\'s groups reach the picker, above the servers', (
    tester,
  ) async {
    await pump(tester, [withGroups()]);
    await tester.tap(findGlyph(Glyph.chevronRight).last);
    await tester.pumpAndSettle();

    expect(find.text('Chosen by the engine'), findsOneWidget);
    expect(find.text('⚡️ Fastest'), findsOneWidget);
    expect(find.text('🛟 Failover'), findsOneWidget);
    expect(
      find.textContaining('Lowest latency of 3'),
      findsOneWidget,
      reason: 'the row says what the group does, not what its type is called',
    );
    expect(
      find.text('VLESS Reality 1'),
      findsNWidgets(2),
      reason: 'the servers are still there, below',
    );

    final header = tester.getTopLeft(find.text('Chosen by the engine')).dy;
    expect(
      header,
      lessThan(tester.getTopLeft(find.text('VLESS Reality 1').last).dy),
    );
  });

  testWidgets('the configuration line counts the groups it offers', (
    tester,
  ) async {
    await pump(tester, [withGroups()]);
    expect(find.textContaining('3 servers · 2 groups'), findsOneWidget);
  });

  testWidgets(
    'a refreshable configuration can be refreshed from the home screen',
    (tester) async {
      await pump(tester, [
        Profile(
          id: 'sub',
          type: ProfileType.subscription,
          name: 'Remnawave',
          subscriptionUrl: 'https://sub.example/t',
          locations: [
            Location(
              id: 's1',
              label: 'Germany',
              proxy: {'type': 'vless', 'server': '1.2.3.4'},
            ),
          ],
        ),
      ]);
      final card = find.widgetWithText(DsCard, 'Remnawave');
      expect(
        find.descendant(of: card, matching: findGlyph(Glyph.refreshCw)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: findGlyph(Glyph.settings)),
        findsOneWidget,
        reason: 'refresh sits beside the gear, it does not replace it',
      );
    },
  );

  testWidgets('a single link has no refresh button, having nothing to re-ask', (
    tester,
  ) async {
    await pump(tester, [profile('a', 'Config')]);
    expect(findGlyph(Glyph.refreshCw), findsNothing);
  });

  testWidgets('the server row names the transport, not just the protocol', (
    tester,
  ) async {
    await pump(tester, [
      Profile(
        id: 'sub',
        type: ProfileType.subscription,
        name: 'Remnawave',
        subscriptionUrl: 'https://sub.example/t',
        locations: [
          Location(
            id: 's1',
            label: 'Germany',
            proxy: {'type': 'vless', 'server': '1.2.3.4', 'network': 'xhttp'},
          ),
        ],
      ),
    ]);
    expect(find.text('VLESS · XHTTP · No TLS'), findsOneWidget);
    expect(
      find.textContaining('1.2.3.4'),
      findsNothing,
      reason: 'the endpoint is not something the interface shows',
    );
  });

  testWidgets('with no configurations Home stays, offering to add one', (
    tester,
  ) async {
    await pump(tester, []);

    expect(find.text('No configuration'), findsOneWidget);
    expect(find.byType(DsCard), findsOneWidget, reason: 'no server row');
    expect(
      find.descendant(of: find.byType(Opacity), matching: find.text('Connect')),
      findsOneWidget,
      reason: 'nothing to connect: the button is dimmed',
    );
    expect(find.textContaining('Logs ·'), findsOneWidget);
    expect(findGlyph(Glyph.settings), findsOneWidget);

    await tester.tap(find.text('Connect'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);

    await tester.tap(find.widgetWithText(DsCard, 'Add a connection'));
    await tester.pumpAndSettle();
    expect(find.byType(StartScreen), findsOneWidget);
    expect(find.byTooltip('Back'), findsOneWidget);
  });
}

class _FixedProfiles extends ProfilesController {
  _FixedProfiles(this.profiles);
  final List<Profile> profiles;

  @override
  ProfilesState build() =>
      ProfilesState(profiles: profiles, activeId: profiles.firstOrNull?.id);
}

class _NoFavorites extends FavoritesController {
  @override
  Favorites build() => const Favorites();
}

class _QuietOnDemand extends OnDemandController {
  @override
  OnDemandPrefs build() => const OnDemandPrefs();
}

class _IdleCore extends VpnCore {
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
}
