import 'package:anoya/core/clash_plan.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/profiles/profile.dart';
import 'package:anoya/core/profiles/profile_refresh.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final a = Location(id: 'a', label: 'A', proxy: {'server': 'a.example'});
  final b = Location(id: 'b', label: 'B', proxy: {'server': 'b.example'});
  final moved = Location(id: 'b', label: 'B', proxy: {'server': 'new.example'});
  const group = ProxyGroup(name: 'Auto', type: 'url-test', members: ['a', 'b']);

  Profile profile(
    List<Location> locations, {
    List<ProxyGroup> groups = const [],
    List<String> dns = const [],
    ClashPlan? plan,
    Routing? providerRouting,
    bool providerRoutingEnabled = true,
  }) => Profile(
    id: 'sub',
    name: 'Subscription',
    type: ProfileType.subscription,
    locations: locations,
    groups: groups,
    dns: dns,
    plan: plan,
    subscriptionRules: plan != null,
    providerRouting: providerRouting,
    providerRoutingEnabled: providerRoutingEnabled,
  );

  test('a removed live group keeps only missing members until deselected', () {
    final current = profile([a, b], groups: [group]);
    final updated = profile([moved]);
    final merged = mergeRefreshedProfile(
      current,
      updated,
      liveSelection: group.id,
    );
    expect(merged.groups, [group]);
    expect(merged.locations, [moved, a]);
    expect(activeConfigChanged(current, merged, group.id), isTrue);

    final next = mergeRefreshedProfile(merged, updated, liveSelection: b.id);
    expect(next.groups, isEmpty);
    expect(next.locations, [moved]);
  });

  test(
    'a changed server affects its group but not another selected server',
    () {
      final before = profile([a, b], groups: [group]);
      final after = profile([a, moved], groups: [group]);
      expect(activeConfigChanged(before, after, a.id), isFalse);
      expect(activeConfigChanged(before, after, group.id), isTrue);
    },
  );

  test('subscription rules can use any server in the plan', () {
    const plan = ClashPlan(
      groups: [],
      rules: [PlanRule(type: 'MATCH', payload: '', target: 'b')],
    );
    final before = profile([a, b], plan: plan);
    expect(
      activeConfigChanged(before, profile([a, moved], plan: plan), a.id),
      isTrue,
    );
    expect(
      activeConfigChanged(
        before,
        profile([a, b], plan: const ClashPlan(groups: [], rules: [])),
        a.id,
      ),
      isTrue,
    );
    expect(
      activeConfigChanged(before, profile([a, b], plan: plan), a.id),
      isFalse,
    );
  });

  test('DNS and enabled provider routing affect the active config', () {
    const routing = Routing(mode: 'proxy', rules: []);
    final before = profile([a]);
    final disabled = profile(
      [a],
      providerRouting: routing,
      providerRoutingEnabled: false,
    );
    expect(activeConfigChanged(before, disabled, a.id), isFalse);
    expect(
      activeConfigChanged(before, profile([a], providerRouting: routing), a.id),
      isTrue,
    );
    expect(
      activeConfigChanged(before, profile([a], dns: ['192.0.2.1']), a.id),
      isTrue,
    );
  });
}
