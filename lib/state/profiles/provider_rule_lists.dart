import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/log.dart';
import '../../core/norm_config.dart';
import '../../core/profiles/profile.dart';
import '../../core/rule_list_store.dart';
import '../../core/vpn_core.dart';
import 'profiles_controller.dart';

const kListsWaitForTunnel = Duration(seconds: 30);

extension ProfileRuleLists on Profile {
  List<RuleList> get allRuleLists => [
    ...?providerRouting?.lists,
    ...?plan?.lists,
  ];

  List<RuleList> get visibleRuleLists => [
    ...?providerRouting?.lists,
    if (usesSubscriptionRules) ...plan!.lists,
  ];

  List<RuleList> get activeRuleLists {
    if (!providerRuleListsEnabled) return const [];
    if (usesSubscriptionRules) return plan!.lists;
    if (routing != null || !providerRoutingEnabled) return const [];
    return providerRouting?.lists ?? const [];
  }

  Future<String> activeRuleListRevision() async {
    final lists = activeRuleLists;
    if (lists.isEmpty) return '';
    return RuleListStore.revision(await RuleListStore.availablePaths(lists));
  }
}

final providerRuleListsProvider =
    FutureProvider.family<List<RuleListStatus>, String>((ref, profileId) async {
      final profile = ref.watch(
        profilesControllerProvider.select(
          (s) => s.profiles.where((p) => p.id == profileId).firstOrNull,
        ),
      );
      final lists = profile?.visibleRuleLists ?? const <RuleList>[];
      if (lists.isEmpty) return const [];
      try {
        return await RuleListStore.status(lists);
      } catch (e) {
        Log.e('rule list status unavailable', '$e');
        return [for (final l in lists) RuleListStatus(list: l, error: '$e')];
      }
    });

Future<void> syncMissingPlanLists(
  Profile? profile,
  VpnCore core,
  Future<void> Function(String) sync,
) async {
  if (profile == null) return;
  final lists = profile.plan?.lists ?? const <RuleList>[];
  if (lists.isEmpty) return;
  final missing = (await RuleListStore.status(
    lists,
  )).where((s) => !s.available).length;
  if (missing == 0) return;
  if (core.status != VpnStatus.connected) {
    final up = await core
        .statusStream()
        .firstWhere(
          (s) => s == VpnStatus.connected || s == VpnStatus.disconnected,
        )
        .timeout(kListsWaitForTunnel, onTimeout: () => VpnStatus.disconnected);
    if (up != VpnStatus.connected) return;
  }
  Log.i('rule lists: $missing missing, downloading with the tunnel up');
  await sync(profile.id);
}
