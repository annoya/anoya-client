import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:anoya/core/parsers/subscription.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anoya/core/amnezia/amnezia_account.dart';
import 'package:anoya/core/corp_domains.dart';
import 'package:anoya/core/ds.dart';
import 'package:anoya/core/mihomo_tun_config.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/on_demand.dart';
import 'package:anoya/core/profiles/profile_store.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/rule_list_store.dart';
import 'package:anoya/core/routing_prefs.dart';
import 'package:anoya/core/theme.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/features/home_screen.dart';
import 'package:anoya/state/favorites_controller.dart';
import 'package:anoya/state/vpn/on_demand_controller.dart';
import 'package:anoya/state/profiles/profiles_controller.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/l10n/l10n.dart';

import 'support/memory_secrets.dart';
import 'support/ds_finders.dart';

void main() {
  Profile profile(String id, String name) => Profile(
    id: id,
    type: ProfileType.subscription,
    name: name,
    locations: [
      Location(
        id: '$id-a',
        label: 'Germany',
        proxy: {'type': 'vless', 'server': '1.1.1.1'},
      ),
      Location(
        id: '$id-b',
        label: 'Japan',
        proxy: {'type': 'vless', 'server': '2.2.2.2'},
      ),
    ],
  );

  Future<void> pump(
    WidgetTester tester, {
    required VpnStatus status,
    bool switching = false,
  }) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vpnCoreProvider.overrideWithValue(_FixedCore(status)),
          onDemandProvider.overrideWith(_QuietOnDemand.new),
          profilesControllerProvider.overrideWith(
            () => _FixedProfiles([
              profile('p1', 'nexus'),
              profile('p2', 'work'),
            ], switching),
          ),
        ],
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const HomeScreen(),
        ),
      ),
    );
    await tester.pump();
  }

  DsRow tile(WidgetTester tester, String title) =>
      tester.widget<DsRow>(findRow(title));

  testWidgets('a connected tunnel keeps both pickers active — no locks', (
    tester,
  ) async {
    await pump(tester, status: VpnStatus.connected);

    expect(findGlyph(Glyph.lock), findsNothing);
    expect(tile(tester, 'nexus').onTap, isNotNull);
    expect(tile(tester, 'Germany').onTap, isNotNull);
  });

  testWidgets('the initial connect is the only state with locks', (
    tester,
  ) async {
    await pump(tester, status: VpnStatus.connecting);

    expect(findGlyph(Glyph.lock), findsNWidgets(2));
    expect(tile(tester, 'nexus').onTap, isNull);
    expect(tile(tester, 'Germany').onTap, isNull);
  });

  testWidgets('a switch in flight announces itself and ignores taps', (
    tester,
  ) async {
    await pump(tester, status: VpnStatus.connected, switching: true);

    expect(find.text('Switching server…'), findsOneWidget);
    expect(findGlyph(Glyph.lock), findsNothing);
    expect(tile(tester, 'nexus').onTap, isNull);
    expect(tile(tester, 'Germany').onTap, isNull);
  });

  test('a core without hot reload says so instead of pretending', () {
    final config = NormConfig(
      version: 1,
      account: Account.fromJson(const {}),
      locations: const [],
    );
    expect(_MinimalCore().reload(config, 'x'), throwsUnsupportedError);
  });

  group('leak invariants', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('vpn-switch-test');
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => tmp.path,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('vpn/control'),
        (call) async => throw PlatformException(code: 'no platform in tests'),
      );
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('vpn/control'),
        null,
      );
      tmp.deleteSync(recursive: true);
    });

    (_RecordingCore, ProfilesController) harness(VpnStatus status) {
      final core = _RecordingCore(status);
      final container = ProviderContainer(
        overrides: [
          vpnCoreProvider.overrideWithValue(core),
          onDemandProvider.overrideWith(_QuietOnDemand.new),
          profilesControllerProvider.overrideWith(
            () => _FixedProfiles([
              profile('p1', 'nexus'),
              profile('p2', 'work'),
            ], false),
          ),
        ],
      );
      addTearDown(container.dispose);
      return (core, container.read(profilesControllerProvider.notifier));
    }

    test(
      'switching a location or profile on a live tunnel is reload-only',
      () async {
        final (core, ctrl) = harness(VpnStatus.connected);

        await ctrl.selectLocation('p1-b');
        await ctrl.setActive('p2');

        expect(
          core.calls,
          ['reload', 'reload'],
          reason:
              'no stop/start anywhere on the switch path — the session '
              'must stay up, or the OS routes fall back and traffic leaks',
        );
      },
    );

    (_RecordingCore, _DelayedProfiles) delayedSwitch() {
      final profiles = _DelayedProfiles([profile('p1', 'nexus')], false);
      final core = _RecordingCore(VpnStatus.connected);
      final c = ProviderContainer(
        overrides: [
          vpnCoreProvider.overrideWithValue(core),
          onDemandProvider.overrideWith(_QuietOnDemand.new),
          profilesControllerProvider.overrideWith(() => profiles),
        ],
      );
      addTearDown(c.dispose);
      c.read(profilesControllerProvider);
      return (core, profiles);
    }

    test('a disconnect supersedes a pending switch before reload', () async {
      final (core, ctrl) = delayedSwitch();
      final switching = ctrl.selectLocation('p1-b');
      await ctrl.disconnect();
      ctrl.requests.single.complete(ctrl.state.active!);
      await switching;
      expect(core.calls, ['disconnect']);
      expect(ctrl.state.switching, isFalse);
    });

    test('a stale settings reload cannot overtake the chosen server', () async {
      final (core, ctrl) = delayedSwitch();
      final settings = ctrl.reapplyTunnelConfig();
      final switching = ctrl.selectLocation('p1-b');
      ctrl.requests.last.complete(ctrl.state.active!);
      await switching;
      ctrl.requests.first.complete(ctrl.state.active!);
      await settings;
      expect(core.calls, ['reload']);
      expect(ctrl.state.selectionId, 'p1-b');
    });

    test(
      'a failed switch cannot roll back edits made during issuance',
      () async {
        useMemorySecrets();
        final (core, ctrl) = delayedSwitch();
        final switching = ctrl.selectLocation('p1-b');
        await ctrl.setRefreshHours('p1', 12);
        ctrl.requests.single.completeError(StateError('refused'));
        await switching;
        expect(core.calls, isEmpty);
        expect(ctrl.state.switching, isFalse);
        expect(ctrl.state.selectionId, 'p1-a');
        expect(ctrl.state.active!.refreshHours, 12);
        expect((await ProfileStore.load()).single.refreshHours, 12);
      },
    );

    for (final target in ['p1-a', 'p1-b']) {
      test(
        'a late failure switching to p1-b cannot clear a newer switch to $target',
        () async {
          final (core, ctrl) = delayedSwitch();
          final first = ctrl.selectLocation('p1-b');
          final next = ctrl.selectLocation(target);
          ctrl.requests.first.completeError(StateError('superseded'));
          await first;
          final pending = ctrl.state;
          ctrl.requests.last.complete(pending.active!);
          await next;
          expect(pending.switching, isTrue);
          expect(pending.notice, isNull);
          expect(core.calls, ['reload']);
          expect(ctrl.state.selectionId, target);
        },
      );
    }

    test('a stale poll cannot revoke or reload another profile', () async {
      final (core, ctrl) = harness(VpnStatus.connected);
      final old = profile('p2', 'work');
      for (final status in ['deactivated', 'active']) {
        await ctrl.maybeReapply(
          old,
          Profile(
            id: old.id,
            name: old.name,
            type: old.type,
            locations: ctrl.state.active!.locations,
            account: Account(displayName: 'A', status: status),
          ),
        );
      }
      expect(core.calls, isEmpty);
    });

    test(
      'DNS and provider policy changes each trigger a live reload',
      () async {
        final before = profile('p1', 'nexus');
        for (final dns in [true, false]) {
          final (core, ctrl) = harness(VpnStatus.connected);
          await ctrl.maybeReapply(
            before,
            Profile(
              id: before.id,
              name: before.name,
              type: before.type,
              locations: before.locations,
              dns: dns ? ['tls://9.9.9.9'] : const [],
              providerRouting: dns
                  ? null
                  : const Routing(
                      mode: 'full',
                      rules: [
                        RoutingRule(
                          type: 'domain',
                          values: ['example.org'],
                          action: 'block',
                        ),
                      ],
                    ),
            ),
          );
          expect(core.calls, ['reload']);
        }
      },
    );

    test('removing a different profile keeps the running selection', () async {
      useMemorySecrets();
      final (core, ctrl) = harness(VpnStatus.connected);
      await ctrl.setActive('p2');
      await ctrl.selectLocation('p2-b');
      core.calls.clear();
      await ctrl.removeProfile('p1');
      expect(ctrl.state.activeId, 'p2');
      expect(ctrl.state.selectionId, 'p2-b');
      expect(core.calls, isEmpty);
    });

    test('a rejected rule set is rolled back in memory and storage', () async {
      useMemorySecrets();
      final (core, ctrl) = harness(VpnStatus.connected);
      final prior = ctrl.state.active!.ruleSetId;
      core.failReload = true;
      await ctrl.setRuleSet('p1', 'work');
      expect(core.calls, ['reload']);
      expect(ctrl.state.active!.ruleSetId, prior);
      expect((await ProfileStore.load()).first.ruleSetId, prior);
      expect(ctrl.state.error, isNotNull);
    });

    test(
      'the live server survives removal from the feed only while selected',
      () {
        final before = profile('p1', 'nexus');
        final offered = before.copyWith(locations: [before.locations.first]);
        final selected = before.locations.last;
        final live = ProfilesController.mergeRefreshed(
          before,
          offered,
          liveSelection: selected.id,
        );
        final next = ProfilesState(
          profiles: [live],
          activeId: live.id,
          selectedLocationId: selected.id,
        );
        expect(next.selectedLocation, same(selected));
        expect(
          ProfilesController.mergeRefreshed(live, offered).locations,
          offered.locations,
        );
      },
    );

    group('concurrent profile refresh', () {
      String feed(String host) =>
          'proxies: [{name: Office, type: trojan, server: $host.example, port: 443, password: demo}]';
      final original = Profile(
        id: 'p',
        name: 'Office',
        type: ProfileType.subscription,
        subscriptionUrl: 'https://feed.example/list',
        locations: parseSubscriptionBody(feed('original')).locations,
        rendering: 'plain',
        providerRoutingProbed: true,
      );
      late ProfilesController ctrl;
      late _RecordingCore core;
      late _DelayedFavorites favorites;
      late Completer<void> started;
      late Completer<http.Response> reply;
      int requests = 0;

      setUp(() {
        useMemorySecrets();
        core = _RecordingCore(VpnStatus.disconnected);
        favorites = _DelayedFavorites();
        final c = ProviderContainer(
          overrides: [
            vpnCoreProvider.overrideWithValue(core),
            favoritesProvider.overrideWith(() => favorites),
            profilesControllerProvider.overrideWith(
              () =>
                  _FixedProfiles([original, profile('other', 'Other')], false),
            ),
          ],
        );
        addTearDown(c.dispose);
        ctrl = c.read(profilesControllerProvider.notifier);
        started = Completer<void>();
        reply = Completer<http.Response>();
        requests = 0;
      });

      Future<Profile> refresh() => http.runWithClient(
        ctrl.refreshActive,
        () => MockClient((_) {
          requests++;
          if (!started.isCompleted) started.complete();
          return reply.future;
        }),
      );

      test(
        'manual and periodic refresh share the fetch and keep local edits',
        () async {
          final poll = refresh();
          await started.future;
          final manual = ctrl.refreshProfile('p');
          await ctrl.setRefreshHours('p', 12);
          reply.complete(http.Response(feed('fresh'), 200));
          await Future.wait([poll, manual]);
          expect(requests, 1);
          final saved = (await ProfileStore.load()).first;
          expect(saved.refreshHours, 12);
          expect(saved.locations.single.proxy['server'], 'fresh.example');
        },
      );

      test(
        'a response during deletion cannot restore the stored profile',
        () async {
          final poll = refresh();
          await started.future;
          final removing = ctrl.removeProfile('p');
          await favorites.started.future;
          reply.complete(http.Response(feed('late'), 200));
          await poll;
          favorites.resume.complete();
          await removing;
          expect(ctrl.state.profileById('p'), isNull);
          expect((await ProfileStore.load()).map((p) => p.id), ['other']);
          expect(core.calls, ['sync']);
        },
      );

      test(
        'a restored profile with the same ID and URL ignores its old request',
        () async {
          final poll = refresh();
          await started.future;
          favorites.resume.complete();
          await ctrl.removeProfile('p');
          await http.runWithClient(
            () async {
              await ctrl.applyFromCloud(original.toJson());
              await ctrl.refreshProfile('p');
            },
            () => MockClient((_) async => http.Response(feed('restored'), 200)),
          );
          reply.complete(http.Response(feed('late'), 200));
          await poll;
          final saved = (await ProfileStore.load()).singleWhere(
            (p) => p.id == 'p',
          );
          expect(saved.locations.single.proxy['server'], 'restored.example');
          expect(ctrl.state.activeId, 'other');
        },
      );

      test(
        'cloud URL replacement starts its own fetch and ignores the old reply',
        () async {
          final poll = refresh();
          await started.future;
          const url = 'https://new.example/list';
          final fresh = Completer<http.Response>();
          final urls = <String>[];
          await http.runWithClient(
            () => ctrl.applyFromCloud({
              ...original.toJson(),
              'subscription_url': url,
            }),
            () => MockClient((request) {
              urls.add(request.url.toString());
              return fresh.future;
            }),
          );
          final pending = ctrl.refreshProfile('p');
          reply.complete(http.Response(feed('late'), 200));
          await poll;
          expect(ctrl.refreshProfile('p'), same(pending));
          fresh.complete(http.Response(feed('fresh'), 200));
          await pending;
          expect(urls, [url]);
          expect(ctrl.state.active!.subscriptionUrl, url);
          expect(
            (await ProfileStore.load()).first.locations.single.proxy['server'],
            'fresh.example',
          );
          expect(core.calls, ['sync']);
        },
      );
    });

    test(
      'a refused refresh keeps the accepted profile and retries the same feed',
      () async {
        useMemorySecrets();
        String feed(String host) =>
            'proxies: [{name: Office, type: trojan, server: $host.example, port: 443, password: demo}]';
        final original = Profile(
          id: 'p',
          name: 'Office',
          type: ProfileType.subscription,
          subscriptionUrl: 'https://feed.example/list',
          locations: parseSubscriptionBody(feed('old')).locations,
          rendering: 'plain',
          providerRoutingProbed: true,
          subscriptionRules: false,
        );
        final core = _RecordingCore(VpnStatus.connected);
        final container = ProviderContainer(
          overrides: [
            vpnCoreProvider.overrideWithValue(core),
            profilesControllerProvider.overrideWith(
              () => _FixedProfiles([original], false),
            ),
          ],
        );
        addTearDown(container.dispose);
        final ctrl = container.read(profilesControllerProvider.notifier);
        var requests = 0;
        Future<Profile> refresh() => http.runWithClient(
          ctrl.refreshActive,
          () => MockClient((_) async {
            requests++;
            return http.Response(feed('new'), 200);
          }),
        );
        core.failReload = true;
        await Future.wait([
          expectLater(refresh(), throwsStateError),
          expectLater(refresh(), throwsStateError),
        ]);
        expect(requests, 1);
        expect(ctrl.state.active, same(original));
        core.failReload = false;
        final accepted = await refresh();
        expect(accepted.locations.single.proxy['server'], 'new.example');
        expect(core.calls, ['reload', 'reload']);
      },
    );

    test(
      'a background list-only update retries a refused reload and then settles',
      () async {
        useMemorySecrets();
        messenger.setMockMethodCallHandler(
          const MethodChannel('vpn/control'),
          (call) async => call.method == 'shared_dir' ? tmp.path : null,
        );
        const body = '''
proxies: [{name: Office, type: trojan, server: a.example, port: 443, password: demo}]
rule-providers:
  ads: {type: http, behavior: domain, url: 'https://lists.example/ads.yaml'}
rules: ['RULE-SET,ads,REJECT', 'MATCH,Office']
''';
        final parsed = parseSubscriptionBody(body);
        final original = Profile(
          id: 'p',
          name: 'Office',
          type: ProfileType.subscription,
          subscriptionUrl: 'https://feed.example/list',
          locations: parsed.locations,
          plan: parsed.plan,
          rendering: 'plain',
          providerRoutingProbed: true,
          subscriptionRules: true,
          providerRuleListsEnabled: true,
        );
        final file = File(
          (await RuleListStore.pathFor(original.plan!.lists.single))!,
        );
        await file.writeAsString('payload: [old.example]');
        await file.setLastModified(
          DateTime.now().subtract(const Duration(days: 9)),
        );
        final core = _RecordingCore(VpnStatus.connected);
        final container = ProviderContainer(
          overrides: [
            vpnCoreProvider.overrideWithValue(core),
            profilesControllerProvider.overrideWith(
              () => _FixedProfiles([original], false),
            ),
          ],
        );
        addTearDown(container.dispose);
        final ctrl = container.read(profilesControllerProvider.notifier);
        Future<Profile> refresh() => http.runWithClient(
          ctrl.refreshActive,
          () => MockClient(
            (req) async => http.Response(
              req.url.host == 'lists.example' ? 'payload: [new.example]' : body,
              200,
            ),
          ),
        );
        core.failReload = true;
        await expectLater(refresh(), throwsStateError);
        core.failReload = false;
        await refresh();
        await refresh();
        await ctrl.syncRuleLists('p');
        expect(core.calls, ['reload', 'reload']);
      },
    );

    test('a poll reapply on a live tunnel is reload-only too', () async {
      final (core, ctrl) = harness(VpnStatus.connected);

      final before = profile('p1', 'nexus');
      final after = Profile(
        id: 'p1',
        type: ProfileType.subscription,
        name: 'nexus',
        locations: [
          Location(
            id: 'p1-a',
            label: 'Germany',
            proxy: {'type': 'vless', 'server': '9.9.9.9'},
          ),
          Location(
            id: 'p1-b',
            label: 'Japan',
            proxy: {'type': 'vless', 'server': '2.2.2.2'},
          ),
        ],
      );
      await ctrl.maybeReapply(before, after);

      expect(
        core.calls,
        ['reload'],
        reason:
            'a background reapply must never stop/start or re-persist '
            'the session — that is the reconnect leak ADR-002 closes',
      );
    });

    test(
      'an account the server turned off is disconnected and told why',
      () async {
        final (core, ctrl) = harness(VpnStatus.connected);
        final before = profile('p1', 'nexus');
        final after = Profile(
          id: 'p1',
          type: ProfileType.selfhosted,
          name: 'nexus',
          locations: before.locations,
          account: Account(displayName: 'Alice', status: 'deactivated'),
        );
        await ctrl.maybeReapply(before, after);

        expect(core.calls, ['disconnect']);
        expect(
          ctrl.state.error?.title,
          L10n.current.accountDeactivatedTitle,
          reason:
              'a tunnel that vanishes on a poll with no word reads as a crash',
        );
      },
    );

    test(
      'a server the poll no longer lists is not a reason to drop the tunnel',
      () async {
        final (core, ctrl) = harness(VpnStatus.connected);
        final before = profile('p1', 'nexus');
        final after = Profile(
          id: 'p1',
          type: ProfileType.subscription,
          name: 'nexus',
          locations: [before.locations.last],
        );
        await ctrl.maybeReapply(before, after);

        expect(
          core.calls,
          isEmpty,
          reason:
              'management drops a worker it has not heard from in 45 s while the '
              'worker keeps serving; disconnecting sends traffic around the tunnel',
        );
      },
    );

    test('a failed switch leaves the running tunnel alone', () async {
      final (core, ctrl) = harness(VpnStatus.connected);
      core.failReload = true;

      await ctrl.selectLocation('p1-b');

      expect(
        core.calls,
        ['reload'],
        reason:
            'no disconnect as error handling: dropping the session is '
            'the one thing that can actually leak',
      );
      final st = ctrl.state;
      expect(st.switching, false);
      expect(st.error, isNotNull, reason: 'the failure is told, not swallowed');
      expect(st.selectionId, 'p1-a', reason: 'the picker stays on the old one');
    });

    test(
      'a failed profile switch stays on the profile the tunnel runs',
      () async {
        final (core, ctrl) = harness(VpnStatus.connected);
        core.failReload = true;

        await ctrl.setActive('p2');

        expect(core.calls, ['reload']);
        final st = ctrl.state;
        expect(st.error, isNotNull);
        expect(st.activeId, 'p1', reason: 'the tunnel is still on this one');
        expect(st.selectionId, 'p1-a');
      },
    );

    test('a routing or DNS setting changed on a live tunnel is applied by a '
        'reload', () async {
      final (core, ctrl) = harness(VpnStatus.connected);
      const before = RoutingPrefs();

      await ctrl.applyRoutingPrefs(before, before.copyWith(lanDirect: false));
      await ctrl.applyRoutingPrefs(
        before,
        before.copyWith(localDns: '10.0.0.1'),
      );
      await ctrl.applyRoutingPrefs(
        before,
        before.copyWith(
          corpDomains: const [
            CorpDomains(server: '10.0.0.2', domains: ['corp.example.com']),
          ],
        ),
      );

      expect(core.calls, ['reload', 'reload', 'reload']);
    });

    test('new geo databases or the same settings never reload a live '
        'tunnel', () async {
      final (core, ctrl) = harness(VpnStatus.connected);
      const before = RoutingPrefs();

      await ctrl.applyRoutingPrefs(
        before,
        before.copyWith(
          geoipUrl: 'https://example.com/geoip.metadb',
          geoUpdatedAt: DateTime(2026),
        ),
      );

      expect(core.calls, [
        'sync',
      ], reason: 'a reload closes every open connection — not for nothing');
    });

    test('a setting changed with the tunnel down waits for the next '
        'start', () async {
      final (core, ctrl) = harness(VpnStatus.disconnected);
      const before = RoutingPrefs();

      await ctrl.applyRoutingPrefs(before, before.copyWith(lanDirect: false));

      expect(core.calls, ['sync']);
    });

    test(
      'one renewal applies before the profile changes and retries a refusal',
      () async {
        const selection = 'amnezia_de_awg';
        final before = Profile(
          id: 'am',
          type: ProfileType.amnezia,
          name: 'Amnezia',
          locations: [
            Location(
              id: selection,
              label: 'Germany',
              proxy: {'type': 'wireguard', 'server': 'old.example'},
            ),
          ],
          amnezia: AmneziaState(
            serviceType: 'premium',
            serviceProtocol: 'awg',
            userCountryCode: '',
            expiries: {
              selection: DateTime.now().add(const Duration(minutes: 2)),
            },
          ),
        );
        final core = _RecordingCore(VpnStatus.connected)..failReload = true;
        final ctrl = _RenewingProfiles([before], false);
        final container = ProviderContainer(
          overrides: [
            vpnCoreProvider.overrideWithValue(core),
            profilesControllerProvider.overrideWith(() => ctrl),
          ],
        );
        addTearDown(container.dispose);
        container.read(profilesControllerProvider);
        await Future.wait(List.generate(5, (_) => ctrl.syncTunnelConfig()));
        expect(ctrl.requests, 1);
        expect(ctrl.state.active, same(before));
        expect(core.calls, ['reload']);
        core.failReload = false;
        await ctrl.syncTunnelConfig();
        expect(ctrl.state.selectedLocation?.proxy['server'], 'new.example');
        expect(core.calls, ['reload', 'reload']);
      },
    );

    test(
      'settings cannot commit a newly issued Amnezia peer on refusal',
      () async {
        const selection = 'amnezia_de_awg';
        final original = Profile(
          id: 'am',
          type: ProfileType.amnezia,
          name: 'Amnezia',
          locations: [
            Location(
              id: selection,
              label: 'Germany',
              proxy: {'type': 'wireguard', 'server': 'old.example'},
            ),
          ],
          amnezia: AmneziaState(
            serviceType: 'premium',
            serviceProtocol: 'awg',
            userCountryCode: '',
          ),
        );
        final ctrl = _RenewingProfiles([original], false);
        final core = _RecordingCore(VpnStatus.connected)..failReload = true;
        final container = ProviderContainer(
          overrides: [
            vpnCoreProvider.overrideWithValue(core),
            profilesControllerProvider.overrideWith(() => ctrl),
          ],
        );
        addTearDown(container.dispose);
        container.read(profilesControllerProvider);
        await ctrl.reapplyTunnelConfig();
        expect(ctrl.state.active, same(original));
        expect(ctrl.state.error, isNotNull);
        core.failReload = false;
        await ctrl.selectLocation(selection);
        expect(ctrl.state.selectedLocation!.proxy['server'], 'new.example');
        expect(core.calls, ['reload', 'reload']);
      },
    );

    test('a routing change on a live Amnezia tunnel keeps the server it '
        'has', () async {
      final core = _RecordingCore(VpnStatus.connected);
      final container = ProviderContainer(
        overrides: [
          vpnCoreProvider.overrideWithValue(core),
          onDemandProvider.overrideWith(_QuietOnDemand.new),
          profilesControllerProvider.overrideWith(
            () => _FixedProfiles([
              Profile(
                id: 'am',
                type: ProfileType.amnezia,
                name: 'Amnezia',
                locations: [
                  Location(
                    id: 'amnezia_de_awg',
                    label: 'Germany',
                    proxy: {'type': 'vless', 'server': '1.1.1.1'},
                  ),
                ],
              ),
            ], false),
          ),
        ],
      );
      addTearDown(container.dispose);
      final ctrl = container.read(profilesControllerProvider.notifier);

      await ctrl.setRoutingEnabled('am', false);

      expect(core.calls, [
        'reload',
      ], reason: 'only a new selection is worth a round trip to the gateway');
      expect(container.read(profilesControllerProvider).notice, isNull);
    });

    test('switching while disconnected never starts a tunnel', () async {
      final (core, ctrl) = harness(VpnStatus.disconnected);

      await ctrl.selectLocation('p1-b');

      expect(core.calls, [
        'sync',
      ], reason: 'only the persisted config is updated for the next start');
    });

    test('the engine never forwards ICMP itself', () {
      final location = Location(
        id: 'a',
        label: 'DE',
        proxy: {'type': 'vless', 'server': '1.1.1.1', 'port': 443, 'uuid': 'u'},
      );
      expect(
        mihomoTunConfigYaml(location),
        contains('disable-icmp-forwarding: true'),
      );
    });

    test('the tun section is identical across locations and routings', () {
      String section(String yaml, String key) {
        final lines = yaml.split('\n');
        final start = lines.indexOf('$key:');
        expect(start, isNot(-1));
        final buf = <String>[lines[start]];
        for (
          var i = start + 1;
          i < lines.length && lines[i].startsWith(' ');
          i++
        ) {
          buf.add(lines[i]);
        }
        return buf.join('\n');
      }

      final vless = Location(
        id: 'a',
        label: 'DE',
        proxy: {'type': 'vless', 'server': '1.1.1.1', 'port': 443, 'uuid': 'u'},
      );
      final trojan = Location(
        id: 'b',
        label: 'JP',
        proxy: {
          'type': 'trojan',
          'server': '2.2.2.2',
          'port': 443,
          'password': 'p',
        },
      );
      const split = Routing(
        mode: 'split',
        rules: [
          RoutingRule(
            type: 'domain-suffix',
            values: ['corp.example.com'],
            action: 'proxy',
          ),
          RoutingRule(type: 'geoip', values: ['ru'], action: 'direct'),
        ],
      );

      final a = mihomoTunConfigYaml(vless);
      final b = mihomoTunConfigYaml(trojan, routing: split);
      final c = mihomoTunConfigYaml(vless, collectLogs: false);
      final d = mihomoTunConfigYaml(
        vless,
        dns: ['https://dns.google/dns-query'],
      );
      for (final other in [b, c, d]) {
        expect(section(other, 'tun'), section(a, 'tun'));
      }
      for (final other in [b, c]) {
        expect(section(other, 'dns'), section(a, 'dns'));
      }
      expect(section(d, 'dns'), isNot(section(a, 'dns')));
      expect(section(d, 'dns'), contains('fake-ip-range: 198.18.0.1/16'));
    });
  });
}

class _DelayedFavorites extends FavoritesController {
  final started = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> forgetProfile(String profileId) {
    started.complete();
    return resume.future;
  }
}

class _FixedProfiles extends ProfilesController {
  _FixedProfiles(this.profiles, this.switching);
  final List<Profile> profiles;
  final bool switching;

  @override
  ProfilesState build() => ProfilesState(
    profiles: profiles,
    activeId: profiles.first.id,
    switching: switching,
  );
}

class _DelayedProfiles extends _FixedProfiles {
  _DelayedProfiles(super.profiles, super.switching);
  final requests = <Completer<Profile>>[];

  @override
  Future<Profile> renewSelection(
    Profile p,
    String selection, {
    bool force = false,
  }) {
    final request = Completer<Profile>();
    requests.add(request);
    return request.future;
  }
}

class _RenewingProfiles extends _FixedProfiles {
  _RenewingProfiles(super.profiles, super.switching);
  int requests = 0;
  @override
  Future<Profile> renewSelection(
    Profile p,
    String selection, {
    bool force = false,
  }) async {
    requests++;
    return p.copyWith(
      locations: [
        Location(
          id: selection,
          label: 'Germany',
          proxy: {'type': 'wireguard', 'server': 'new.example'},
        ),
      ],
      amnezia: p.amnezia!.copyWith(expiries: const {}),
    );
  }
}

class _QuietOnDemand extends OnDemandController {
  @override
  OnDemandPrefs build() => const OnDemandPrefs();
}

class _FixedCore extends VpnCore {
  _FixedCore(this._status);
  final VpnStatus _status;

  @override
  VpnStatus get status => _status;

  @override
  Stream<VpnStatus> statusStream() => const Stream.empty();

  @override
  Future<void> load(NormConfig config) async {}

  @override
  Future<void> connect(String locationId) async {}

  @override
  Future<void> disconnect() async {}
}

class _MinimalCore extends _FixedCore {
  _MinimalCore() : super(VpnStatus.connected);
}

class _RecordingCore extends _FixedCore {
  _RecordingCore(super.status);

  final calls = <String>[];
  bool failReload = false;

  @override
  Future<void> load(NormConfig config) async => calls.add('load');

  @override
  Future<void> connect(String locationId) async => calls.add('connect');

  @override
  Future<void> disconnect() async => calls.add('disconnect');

  @override
  Future<void> reload(NormConfig config, String locationId) async {
    calls.add('reload');
    if (failReload) throw StateError('engine rejected the config');
  }

  @override
  Future<void> syncConfig(NormConfig config, String locationId) async =>
      calls.add('sync');

  @override
  Future<void> removeSystemProfile() async => calls.add('remove');
}
