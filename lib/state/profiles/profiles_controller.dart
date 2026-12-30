import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/api_client.dart';
import '../../core/amnezia/amnezia_renewal.dart';
import '../../core/amnezia/amnezia_source.dart';
import '../../core/amnezia/vpn_key.dart';
import '../../core/amnezia/gateway.dart';
import '../../core/app_error.dart';
import '../../core/cloud_sync.dart';
import '../../core/profiles/config_source.dart';
import '../../core/effective_config.dart';
import '../../core/geo_store.dart';
import '../../core/log.dart';
import '../../core/norm_config.dart';
import '../../core/vpn/on_demand.dart';
import '../../core/parsers/subscription.dart' show parseImportInput;
import '../../core/profiles/profile.dart';
import '../../core/profiles/profile_import.dart';
import '../../core/profiles/profile_refresh.dart';
import '../../core/profiles/profile_store.dart';
import '../../core/routing_prefs.dart';
import '../../core/rule_list_store.dart';
import '../../core/vpn/vpn_core.dart';
import '../../l10n/l10n.dart';
import '../favorites_controller.dart';
import '../vpn/on_demand_controller.dart';
import 'profile_polling.dart';
import 'profiles_state.dart';
import 'provider_rule_lists.dart';
import '../providers.dart';
import '../ready_gate.dart';
import '../routing_status.dart';
import '../vpn/session.dart';

export 'profile_polling.dart' show kConfigPollInterval, kReapplyMinGap;
export 'profiles_state.dart';
export 'provider_rule_lists.dart' show kListsWaitForTunnel;

part '../vpn/connection_controller.dart';

const kTunnelStartGrace = Duration(seconds: 3);

class ProfilesController extends Notifier<ProfilesState> with ReadyGate {
  late final _renewal = AmneziaRenewal(
    onDue: syncTunnelConfig,
    apply: _applyRenewal,
  );
  late final _polling = ProfilePolling(
    activeProfile: () => state.active,
    refreshActive: refreshActive,
  );

  late final _connection = ConnectionController._(
    this,
    ref,
    () => state,
    (next) => state = next,
  );

  @override
  ProfilesState build() {
    _polling.start();
    ref.onDispose(_polling.dispose);
    listenSelf((_, next) {
      _renewal.schedule(next.active?.amnezia?.expiries[next.selectionId]);
    });
    ref.onDispose(_renewal.dispose);
    ref.listen(tunnelSessionProvider, (before, next) {
      if (before?.status == VpnStatus.connected && !next.connected) {
        _connection.cancelSwitch();
      }
      final reason = next.disconnectError;
      if (reason == null) return;
      Log.e('tunnel stopped on its own', reason);
      state = state.copyWith(
        error: AppError(L10n.current.profilesTunnelStopped, detail: reason),
      );
    });
    _syncOnTunnelInputs();
    _rememberSelection();
    ready = _init();
    return const ProfilesState(loading: true);
  }

  void _rememberSelection() {
    String? lastProfile;
    String? lastSelection;
    listenSelf((_, next) {
      if (next.loading) return;
      final profileId = next.active?.id;
      final selectionId = next.selectionId;
      if (profileId == lastProfile && selectionId == lastSelection) return;
      lastProfile = profileId;
      lastSelection = selectionId;
      unawaited(
        ProfileStore.saveSelection(
          profileId,
          selectionId,
        ).catchError((Object e) => Log.e('selection not saved', '$e')),
      );
    });
  }

  Future<void> _init() async {
    unawaited(GeoStore.maybeAutoUpdate());
    final profiles = await ProfileStore.load();
    final saved = await ProfileStore.loadSelection();
    if (!ref.mounted) return;
    state = ProfilesState.restore(
      profiles,
      profileId: saved.profileId,
      selectionId: saved.selectionId,
    );
  }

  Future<void> addSelfhosted(
    String serverUrl,
    String username,
    String password,
  ) async => _append(await importSelfhosted(serverUrl, username, password));

  Future<void> addSelfhostedOIDC(
    String serverUrl,
    AuthProvider provider,
  ) async => _append(await importSelfhostedOIDC(serverUrl, provider));

  Future<AuthConfig> authConfig(String serverUrl) =>
      ApiClient(serverUrl).authConfig();

  Future<void> addSubscriptionUrl(
    String name,
    String url, {
    ListConsent? consent,
  }) async => _appendWithMode(await importSubscriptionUrl(name, url), consent);

  Future<void> addFromText(
    String text, {
    String? name,
    ListConsent? consent,
  }) async => await parseImportInput(text, parseAmneziaVpnKey) != null
      ? addAmneziaKey(text)
      : _appendWithMode(await importText(text, name: name), consent);

  Future<void> _appendWithMode(Profile added, ListConsent? consent) async {
    final p = await withModeChosen(added, consent);
    await _append(p);
    if (p.usesSubscriptionRules && p.plan!.lists.isNotEmpty) {
      unawaited(syncRuleLists(p.id));
    }
  }

  Future<void> addAmneziaKey(String text) async =>
      _append(await importAmneziaKey(text));

  Future<void> _append(Profile p) async {
    await ready;
    final profiles = [...state.profiles, p];
    await ProfileStore.save(profiles);
    final status = ref.read(vpnCoreProvider).status;
    final tunnelInUse =
        state.active != null &&
        (status == VpnStatus.connected ||
            status == VpnStatus.connecting ||
            state.preparing ||
            state.switching);
    if (tunnelInUse) {
      state = state.copyWith(profiles: profiles);
      return;
    }
    state = ProfilesState(
      profiles: profiles,
      activeId: p.id,
      selectedLocationId: p.locations.firstOrNull?.id,
    );
    await syncTunnelConfig();
  }

  @visibleForTesting
  Future<Profile> renewSelection(
    Profile p,
    String selection, {
    bool force = false,
  }) => configSourceFor(p).resolveSelection(selection, force: force);

  Future<void> _saveIssued(
    Profile before,
    Profile resolved,
    String selection,
  ) async {
    if (identical(before, resolved) ||
        !ref.mounted ||
        !state.matchesSelection(before, selection)) {
      return;
    }
    try {
      await _replace(resolved);
    } catch (e) {
      Log.e('applied server could not be saved', '$e');
    }
  }

  Future<void> _applyRenewal(Profile p, String selection) async {
    final core = ref.read(vpnCoreProvider);
    final resolved = await renewSelection(p, selection);
    if (!ref.mounted || identical(p, resolved)) return;
    final config = await buildNormConfig(resolved);
    if (!ref.mounted ||
        !state.matchesSelection(p, selection) ||
        state.switching ||
        state.preparing) {
      return;
    }
    final live = core.status == VpnStatus.connected;
    if (!live && core.status != VpnStatus.disconnected) return;
    state = state.copyWith(switching: true);
    try {
      if (live) {
        await core.reload(config, selection);
      } else {
        await core.syncConfig(config, selection);
      }
      await _saveIssued(p, resolved, selection);
    } finally {
      if (ref.mounted) state = state.copyWith(switching: false);
    }
  }

  Future<void> _replace(Profile p) async {
    state = state.copyWith(profiles: state.profilesReplacing(p));
    await ProfileStore.save(state.profiles);
  }

  Future<void> removeProfile(String id) async {
    await ready;
    final removed = state.profileById(id);
    if (removed == null) return;
    _discardRefresh(id);
    await configSourceFor(removed).dispose();
    if (!ref.mounted) return;
    final before = state;
    final wasActive = id == before.activeId;
    final profiles = before.profiles.where((p) => p.id != id).toList();
    final next = wasActive
        ? ProfilesState.restore(profiles)
        : before.copyWith(profiles: profiles);
    state = next;
    try {
      await ProfileStore.save(profiles);
    } catch (_) {
      if (ref.mounted && identical(state, next)) state = before;
      rethrow;
    }
    if (!ref.mounted) return;
    await ref.read(favoritesProvider.notifier).forgetProfile(id);
    if (!ref.mounted || !wasActive || state.activeId != next.activeId) return;
    if (state.profiles.isEmpty) {
      await ref.read(vpnCoreProvider).removeSystemProfile();
      await ref.read(onDemandProvider.notifier).forget();
    } else {
      await syncTunnelConfig();
    }
  }

  Future<void> applyFromCloud(Map<String, dynamic> recipe) async {
    await ready;
    final id = recipe['id'] as String;
    await saveRecipeSecrets(id, recipe);
    final local = state.profileById(id);
    final next = profileFromRecipe(recipe, local);
    if (profileSourceChanged(local, next)) _discardRefresh(id);
    if (local == null) {
      state = state.copyWith(profiles: [...state.profiles, next]);
      await ProfileStore.save(state.profiles);
    } else {
      await _replace(next);
    }
    if (!ref.mounted || profileSourceChanged(state.profileById(id), next)) {
      return;
    }
    switch (profileSyncAction(local, next, activeId: state.active?.id)) {
      case ProfileSyncAction.none:
        return;
      case ProfileSyncAction.refresh:
        unawaited(
          refreshProfile(id).then(
            (_) {},
            onError: (Object e) =>
                Log.e('synced configuration not refreshed', '$e'),
          ),
        );
      case ProfileSyncAction.syncListsAndApply:
        await RuleListStore.sync(next.allRuleLists);
        ref.invalidate(providerRuleListsProvider(id));
        await _connection.applySelection(
          undo: state.copyWith(profiles: state.profilesReplacing(local!)),
        );
      case ProfileSyncAction.applyRouting:
        await _connection.applySelection();
    }
  }

  Future<void> setActive(String id) async {
    await ready;
    final p = state.profileById(id);
    final before = state;
    state = ProfilesState(
      profiles: state.profiles,
      activeId: id,
      selectedLocationId: p?.locations.firstOrNull?.id,
    );
    final live = ref.read(vpnCoreProvider).status == VpnStatus.connected;
    await _connection.applySelection(undo: live ? before : null, reissue: true);
  }

  Future<void> selectLocation(String id) async {
    final before = state;
    state = state.copyWith(selectedLocationId: id);
    await _connection.applySelection(undo: before, reissue: true);
  }

  Future<Profile> refreshActive() async {
    final p = state.active;
    if (p == null) throw StateError('no active profile');
    return refreshProfile(p.id);
  }

  @visibleForTesting
  static const mergeRefreshed = mergeRefreshedProfile;

  final _refreshes = <String, Future<Profile>>{};

  void _discardRefresh(String id) {
    _refreshes.remove(id);
    _pendingLists.remove(id);
  }

  Future<Profile> refreshProfile(String id) {
    final running = _refreshes[id];
    if (running != null) return running;
    late final Future<Profile> request;
    bool current() => ref.mounted && identical(_refreshes[id], request);
    request = _refreshProfile(id, current).whenComplete(() {
      if (identical(_refreshes[id], request)) _refreshes.remove(id);
    });
    return _refreshes[id] = request;
  }

  Future<Profile> _refreshProfile(
    String id,
    bool Function() stillCurrent,
  ) async {
    await ready;
    final p = state.profileById(id);
    if (p == null) throw StateError('unknown profile $id');
    final priorRevision = await p.activeRuleListRevision();
    if (!stillCurrent()) return p;
    final updated = await configSourceFor(p).refresh();
    if (!stillCurrent() || identical(updated, p)) return p;
    final revision = await updated.activeRuleListRevision();
    if (!stillCurrent()) return p;
    final current = state.profileById(id);
    if (current == null) return p;
    if (priorRevision != revision) _pendingLists.add(id);
    if (current.type == ProfileType.amnezia &&
        (!identical(current, p) || (state.activeId == id && state.switching))) {
      return current;
    }
    final live =
        id == state.activeId &&
        ref.read(vpnCoreProvider).status == VpnStatus.connected;
    final selection = live && !current.usesSubscriptionRules
        ? state.selectionId
        : null;
    final merged = mergeRefreshed(current, updated, liveSelection: selection);
    if (selection != null && state.selectedLocationId != selection) {
      state = state.copyWith(selectedLocationId: selection);
    }
    if (live && current.type != ProfileType.amnezia) {
      if (state.switching || state.preparing) return current;
      final accepted = await maybeReapply(current, merged);
      if (!accepted ||
          !stillCurrent() ||
          !identical(state.profileById(id), current)) {
        return current;
      }
    }
    _pendingLists.remove(id);
    await _replace(merged);
    if (!stillCurrent()) return merged;
    await RuleListStore.prune(state.profiles.expand((p) => p.allRuleLists));
    if (!stillCurrent()) return merged;
    if (id == state.activeId &&
        (!live || current.type == ProfileType.amnezia)) {
      await syncTunnelConfig();
    }
    return state.profileById(id) ?? merged;
  }

  Future<void> setRefreshHours(String profileId, int? hours) async {
    await ready;
    final p = state.profileById(profileId);
    if (p == null) return;
    await _replace(p.copyWith(refreshHours: (value: hours)));
  }

  Future<void> setRuleSet(String profileId, String ruleSetId) => _updateRouting(
    profileId,
    (p) => p.copyWith(ruleSetId: ruleSetId, routingEnabled: true),
  );

  Future<void> setRoutingEnabled(String profileId, bool enabled) =>
      _updateRouting(profileId, (p) => p.copyWith(routingEnabled: enabled));

  Future<void> setProviderRoutingEnabled(String profileId, bool enabled) =>
      _updateRouting(
        profileId,
        (p) => p.copyWith(providerRoutingEnabled: enabled),
      );

  Future<bool> setSubscriptionRules(
    String profileId,
    bool enabled, {
    ListConsent? consent,
  }) async {
    await ready;
    final p = state.profileById(profileId);
    if (p == null || p.plan == null) return false;
    if (enabled && p.needsListConsent) {
      if (!(await consent?.call(p) ?? false)) return false;
    }
    await _updateRouting(
      profileId,
      (p) => p.copyWith(
        subscriptionRules: enabled,
        providerRuleListsEnabled:
            p.providerRuleListsEnabled || (enabled && p.plan!.lists.isNotEmpty),
      ),
    );
    if (state.profileById(profileId)?.subscriptionRules != enabled) {
      return false;
    }
    if (enabled && p.plan!.lists.isNotEmpty) {
      unawaited(syncRuleLists(profileId));
    }
    return true;
  }

  Future<void> setGroupChoice(String profileId, String group, String? choice) =>
      _updateRouting(profileId, (p) {
        final choices = {...p.groupChoices};
        if (choice == null) {
          choices.remove(group);
        } else {
          choices[group] = choice;
        }
        return p.copyWith(groupChoices: choices);
      });

  Future<void> setProviderRuleListsEnabled(
    String profileId,
    bool enabled,
  ) async {
    await ready;
    final p = state.profileById(profileId);
    if (p == null) return;
    if (enabled) {
      await RuleListStore.sync(p.allRuleLists);
      ref.invalidate(providerRuleListsProvider(profileId));
    }
    await _updateRouting(
      profileId,
      (p) => p.copyWith(providerRuleListsEnabled: enabled),
    );
  }

  final _pendingLists = <String>{};

  Future<List<RuleListStatus>> syncRuleLists(String profileId) async {
    await ready;
    final profile = state.profileById(profileId);
    if (profile == null) return const [];
    final lists = profile.allRuleLists;
    if (lists.isEmpty) return const [];
    final before = await profile.activeRuleListRevision();
    final status = await RuleListStore.sync(lists);
    ref.invalidate(providerRuleListsProvider(profileId));
    final changed = before != await profile.activeRuleListRevision();
    final p = state.active;
    if (p != null &&
        p.id == profileId &&
        state.activeId == profileId &&
        p.activeRuleLists.isNotEmpty &&
        (_pendingLists.contains(profileId) || changed)) {
      _pendingLists.add(profileId);
      await _connection.applySelection();
      if (state.activeId == profileId &&
          state.error == null &&
          state.notice == null) {
        _pendingLists.remove(profileId);
      }
    }
    return status;
  }

  Future<void> _updateRouting(
    String profileId,
    Profile Function(Profile) change,
  ) async {
    await ready;
    final p = state.profileById(profileId);
    if (p == null) return;
    final before = state;
    await _replace(change(p));
    if (profileId == state.activeId) {
      await _connection.applySelection(undo: before);
    }
  }

  Future<void> connect() => _connection.connect(ready);

  Future<void> disconnect() => _connection.disconnect();

  void clearError() => state = state.copyWith(error: null);

  void clearNotice() => state = state.copyWith(notice: null);

  void _syncOnTunnelInputs() {
    ref.listen(routingPrefsProvider, (before, after) {
      if (before != null &&
          ref.read(routingPrefsProvider.notifier).editedHere) {
        applyRoutingPrefs(before, after);
      } else {
        syncTunnelConfig();
      }
    });
    ref.listen(ruleSetRevisionProvider, (_, _) => syncTunnelConfig());
    ref.listen(
      appPrefsProvider.select((p) => p.collectLogs),
      (_, _) => syncTunnelConfig(),
    );
  }

  @visibleForTesting
  Future<void> applyRoutingPrefs(
    RoutingPrefs before,
    RoutingPrefs after,
  ) async {
    if (_engineInputs(before) == _engineInputs(after)) {
      return syncTunnelConfig();
    }
    return reapplyTunnelConfig();
  }

  Future<void> reapplyTunnelConfig() => _connection.reapplyTunnelConfig();

  static String _engineInputs(RoutingPrefs p) => jsonEncode([
    p.lanDirect,
    p.defaultDns,
    p.localDns,
    [for (final c in p.corpDomains) c.toJson()],
  ]);

  Future<void> syncTunnelConfig() async {
    final p = state.active;
    final selection = state.selectionId;
    if (p == null || selection == null) return;
    try {
      if (p.type == ProfileType.amnezia &&
          !AmneziaSource(p).isFresh(selection)) {
        if (!state.switching && !state.preparing) {
          await _renewal.renew(p, selection);
        }
        return;
      }
      if (state.switching) return;
      final config = await buildNormConfig(p);
      if (!ref.mounted ||
          state.switching ||
          !state.matchesSelection(p, selection)) {
        return;
      }
      await ref.read(vpnCoreProvider).syncConfig(config, selection);
    } catch (e) {
      Log.e('tunnel config sync failed', '$e');
    }
  }

  Future<bool> applyOnDemand(
    OnDemandPrefs prefs, {
    required bool Function() stillCurrent,
  }) async {
    bool current() => ref.mounted && stillCurrent();
    while (current()) {
      final profile = state.active;
      final core = ref.read(vpnCoreProvider);
      if (profile == null) return core.applyOnDemand(prefs);

      final selection = state.selectionId;
      final locationId = state.selectedLocation?.id;
      final resolved = await _resolveOnDemandProfile(
        profile,
        stillCurrent: current,
      );
      if (!current()) return false;
      if (!state.matchesSelection(resolved, selection)) continue;

      final config = await buildNormConfig(resolved);
      if (!current()) return false;
      if (!state.matchesSelection(resolved, selection)) continue;
      return core.applyOnDemand(prefs, config: config, locationId: locationId);
    }
    return false;
  }

  Future<NormConfig> effectiveConfig(Profile p) async =>
      buildNormConfig(await _resolveOnDemandProfile(p));

  Future<Profile> _resolveOnDemandProfile(
    Profile p, {
    bool Function()? stillCurrent,
  }) async {
    final selection = state.selectionId;
    if (selection == null ||
        ref.read(vpnCoreProvider).status == VpnStatus.connected) {
      return p;
    }
    final resolved = await renewSelection(p, selection);
    if (!identical(resolved, p) &&
        ref.mounted &&
        state.matchesSelection(p, selection) &&
        (stillCurrent?.call() ?? true)) {
      await _replace(resolved);
    }
    return resolved;
  }

  @visibleForTesting
  Future<bool> maybeReapply(Profile before, Profile after) async {
    final core = ref.read(vpnCoreProvider);
    if (core.status != VpnStatus.connected) return false;

    if (state.activeId != before.id || after.id != before.id) return false;
    if (after.account != null && !after.account!.canConnect) {
      Log.i('poll: account ${after.account!.status} — disconnecting');
      await disconnect();
      state = state.copyWith(
        error: describeAccountStatus(after.account!.status),
      );
      return true;
    }
    final locId = state.selectionId;
    if (locId == null) return false;
    if (!after.usesSubscriptionRules && !after.offersSelection(locId)) {
      Log.i('poll: connected server no longer offered — tunnel left running');
      return false;
    }

    if (!activeConfigChanged(before, after, locId) &&
        !_pendingLists.contains(before.id)) {
      return true;
    }
    final deferred = _polling.deferIfNeeded(
      stillCurrent: () =>
          ref.mounted &&
          state.activeId == before.id &&
          core.status == VpnStatus.connected,
    );
    if (deferred) return false;
    final active = state.active;
    final config = await buildNormConfig(after);
    if (!ref.mounted ||
        !state.matchesSelection(active, locId) ||
        state.switching ||
        core.status != VpnStatus.connected) {
      return false;
    }
    Log.i('poll: active config changed — hot-reloading to apply');
    await core.reload(config, locId);
    _polling.markApplied();
    return true;
  }
}

typedef ListConsent = Future<bool> Function(Profile profile);

Future<Profile> withModeChosen(Profile p, ListConsent? consent) async {
  final plan = p.plan;
  if (plan == null) return p;
  final yes = plan.lists.isEmpty || (await consent?.call(p) ?? false);
  return p.copyWith(
    subscriptionRules: yes,
    providerRuleListsEnabled: yes && plan.lists.isNotEmpty,
  );
}

final profilesControllerProvider =
    NotifierProvider<ProfilesController, ProfilesState>(ProfilesController.new);
