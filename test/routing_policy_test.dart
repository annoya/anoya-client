import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/routing_policy.dart';
import 'package:anoya/core/rule_set.dart';

void main() {
  const localSet = RuleSet(
    id: 'work',
    name: 'Work',
    mode: RoutingMode.split,
    rules: [
      RoutingRule(
        type: 'domain-suffix',
        values: ['corp.example'],
        action: 'proxy',
      ),
    ],
  );
  Future<RuleSet> load(String? id) async => localSet;

  Profile profile({
    Routing? managed,
    Routing? provider,
    bool providerOn = true,
    bool listsOn = false,
    bool localOn = false,
  }) => Profile(
    id: 'p1',
    type: managed != null ? ProfileType.selfhosted : ProfileType.subscription,
    name: 'Config',
    locations: const [],
    routing: managed,
    providerRouting: provider,
    providerRoutingEnabled: providerOn,
    providerRuleListsEnabled: listsOn,
    routingEnabled: localOn,
    ruleSetId: 'work',
  );

  const providerRouting = Routing(
    mode: 'split',
    rules: [
      RoutingRule(type: 'rule-list', values: ['reject'], action: 'block'),
      RoutingRule(type: 'domain-suffix', values: ['ip.me'], action: 'proxy'),
    ],
    lists: [
      RuleList(
        name: 'reject',
        url: 'https://lists.example/r.yaml',
        behavior: 'domain',
      ),
    ],
  );

  test(
    'a self-hosted policy outranks everything and cannot be switched off',
    () async {
      const managed = Routing(mode: 'full', rules: []);
      final policy = routingPolicyFor(
        profile(managed: managed, provider: providerRouting, localOn: true),
        loadRuleSet: load,
      );
      expect(
        policy,
        isA<ManagedRoutingPolicy>(),
        reason: 'the server would only re-apply it; a switch would be a lie',
      );
      expect((await policy.resolve()).rules, isEmpty);
    },
  );

  test('a provider policy applies while the user leaves it on', () async {
    final policy = routingPolicyFor(
      profile(provider: providerRouting),
      loadRuleSet: load,
    );
    expect(policy, isA<ProviderRoutingPolicy>());
  });

  test(
    'refusing a provider policy hands the device its own set back',
    () async {
      final policy = routingPolicyFor(
        profile(provider: providerRouting, providerOn: false, localOn: true),
        loadRuleSet: load,
      );
      expect(policy, isA<LocalRoutingPolicy>());
      expect((await policy.resolve()).rules.single.value, 'corp.example');
    },
  );

  test('local routing switched off means no rules at all', () async {
    final policy = routingPolicyFor(profile(localOn: false), loadRuleSet: load);
    final routing = await policy.resolve();
    expect(routing.rules, isEmpty);
    expect(
      routing.mode,
      'full',
      reason: 'off means everything through the tunnel',
    );
  });

  test('a split set with nothing to tunnel carries everything', () async {
    Future<Routing> resolved(List<RoutingRule> rules) => routingPolicyFor(
      profile(localOn: true),
      loadRuleSet: (_) async => RuleSet(
        id: 'work',
        name: 'Work',
        mode: RoutingMode.split,
        rules: rules,
      ),
    ).resolve();

    expect((await resolved(const [])).mode, 'full');

    const around = RoutingRule(
      type: 'domain-suffix',
      values: ['ru.example'],
      action: 'direct',
    );
    final exceptionsOnly = await resolved(const [around]);
    expect(exceptionsOnly.mode, 'full');
    expect(exceptionsOnly.rules.single.value, 'ru.example');

    expect((await resolved(localSet.rules)).mode, 'split');
  });

  group('a provider policy and its lists', () {
    test('list rules are removed until the user accepts the lists', () async {
      final policy =
          routingPolicyFor(
                profile(provider: providerRouting),
                loadRuleSet: load,
              )
              as ProviderRoutingPolicy;
      final routing = await policy.resolve();
      expect(routing.rules.map((r) => r.value), ['ip.me']);
      expect(
        routing.lists,
        isEmpty,
        reason:
            'a definition with no rule using it would only invite a download',
      );
      expect(
        policy.routing.rules.where((r) => r.needsRuleList).length,
        1,
        reason: 'the count is what makes the switch worth offering',
      );
    });

    test(
      'accepted, the whole policy is carried, definitions included',
      () async {
        final policy =
            routingPolicyFor(
                  profile(provider: providerRouting, listsOn: true),
                  loadRuleSet: load,
                )
                as ProviderRoutingPolicy;
        final routing = await policy.resolve();
        expect(routing.rules.length, 2);
        expect(routing.lists.single.name, 'reject');
        expect(policy.listsEnabled, isTrue);
      },
    );

    test(
      'a split that tunnels only through lists is full until they are accepted',
      () async {
        const listsOnly = Routing(
          mode: 'split',
          rules: [
            RoutingRule(
              type: 'rule-list',
              values: ['blocked'],
              action: 'proxy',
            ),
            RoutingRule(
              type: 'domain-suffix',
              values: ['ru.example'],
              action: 'direct',
            ),
          ],
          lists: [],
        );
        final off = await routingPolicyFor(
          profile(provider: listsOnly),
          loadRuleSet: load,
        ).resolve();
        expect(
          off.mode,
          'full',
          reason: 'a split with nothing to tunnel sends everything around it',
        );
        expect(off.rules.single.value, 'ru.example');

        final on = await routingPolicyFor(
          profile(provider: listsOnly, listsOn: true),
          loadRuleSet: load,
        ).resolve();
        expect(on.mode, 'split');
      },
    );
  });
}
