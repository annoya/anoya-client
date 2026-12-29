import 'dart:convert';

import '../norm_config.dart';
import 'profile.dart';

Profile mergeRefreshedProfile(
  Profile current,
  Profile updated, {
  String? liveSelection,
}) {
  final missingGroup =
      liveSelection != null &&
          updated.groups.every((g) => g.id != liveSelection)
      ? current.groups.where((g) => g.id == liveSelection).firstOrNull
      : null;
  final keep = {liveSelection, ...?missingGroup?.members};
  final available = {for (final l in updated.locations) l.id};
  return current
      .withBundle(
        locations: [
          ...updated.locations,
          for (final l in current.locations)
            if (keep.contains(l.id) && !available.contains(l.id)) l,
        ],
        account: updated.account,
        routing: updated.routing,
        dns: updated.dns,
        deviceLimitActive: updated.deviceLimitActive,
        deviceLimitReached: updated.deviceLimitReached,
        unsupportedServers: updated.unsupportedServers,
        groups: [...updated.groups, ?missingGroup],
        plan: updated.plan,
        providerRouting: updated.providerRouting,
        providerRoutingSkipped: updated.providerRoutingSkipped,
        providerRoutingProbed: updated.providerRoutingProbed,
        providerInfo: updated.providerInfo,
        usedFallback: updated.usedFallback,
        rendering: updated.rendering,
        renderingProbed: updated.renderingProbed,
        refreshedAt: updated.refreshedAt ?? DateTime.now(),
        amnezia: updated.amnezia == null
            ? current.amnezia
            : (current.amnezia ?? updated.amnezia!).copyWith(
                account: updated.amnezia!.account,
              ),
      )
      .copyWith(subscriptionUrl: updated.subscriptionUrl);
}

bool offersSelection(Profile profile, String id) => ProxyGroup.isGroupId(id)
    ? profile.groups.any((g) => g.id == id)
    : profile.locations.any((l) => l.id == id);

bool activeConfigChanged(Profile before, Profile after, String selectionId) {
  if (_policy(before) != _policy(after)) return true;
  if (jsonEncode(_proxyOf(before, selectionId)) !=
      jsonEncode(_proxyOf(after, selectionId))) {
    return true;
  }
  if (!after.usesSubscriptionRules) return false;
  return jsonEncode(before.plan?.toJson()) !=
          jsonEncode(after.plan?.toJson()) ||
      jsonEncode(before.locations.map((l) => l.proxy).toList()) !=
          jsonEncode(after.locations.map((l) => l.proxy).toList());
}

String _policy(Profile p) => jsonEncode([
  p.dns,
  p.usesSubscriptionRules,
  if (!p.usesSubscriptionRules)
    (p.routing ?? (p.providerRoutingEnabled ? p.providerRouting : null))
        ?.toJson(),
]);

Object? _proxyOf(Profile p, String locId) {
  if (ProxyGroup.isGroupId(locId)) {
    for (final g in p.groups) {
      if (g.id != locId) continue;
      final byId = {for (final l in p.locations) l.id: l.proxy};
      return [g.toJson(), for (final m in g.members) byId[m]];
    }
    return null;
  }
  for (final l in p.locations) {
    if (l.id == locId) return l.proxy;
  }
  return null;
}
