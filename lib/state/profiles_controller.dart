import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_client.dart';
import '../core/amnezia/amnezia_source.dart';
import '../core/amnezia/vpn_key.dart';
import '../core/amnezia/gateway.dart';
import '../core/app_error.dart';
import '../core/cloud_sync.dart';
import '../core/config_source.dart';
import '../core/effective_config.dart';
import '../core/geo_store.dart';
import '../core/log.dart';
import '../core/norm_config.dart';
import '../core/parsers/subscription.dart' show parseImportInput;
import '../core/profile.dart';
import '../core/profile_import.dart';
import '../core/profile_store.dart';
import '../core/routing_prefs.dart';
import '../core/rule_list_store.dart';
import '../core/vpn_core.dart';
import '../l10n/l10n.dart';
import 'favorites_controller.dart';
import 'on_demand_controller.dart';
import 'profiles_state.dart';
import 'provider_rule_lists.dart';
import 'providers.dart';
import 'ready_gate.dart';
import 'routing_status.dart';

export 'profiles_state.dart';

const kConfigPollInterval = kMinRefreshGap;

const kReapplyMinGap = Duration(minutes: 1);

const kTunnelStartGrace = Duration(seconds: 3);

const kListsWaitForTunnel = Duration(seconds: 30);

class ProfilesController extends Notifier<ProfilesState> with ReadyGate {
  Timer? _renewalTimer;
  Future<void>? _renewal;
  (String, String)? _renewing;
  Timer? _timer;
  DateTime _lastReapply = DateTime.fromMillisecondsSinceEpoch(0);

  Timer? _deferredPoll;

  bool _stopExpected = false;
  StreamSubscription<VpnStatus>? _statusSub;

  @override
  ProfilesState build() {
    _timer = Timer.periodic(kConfigPollInterval, (_) => _poll());
    ref.onDispose(() => _timer?.cancel());
    ref.onDispose(() => _deferredPoll?.cancel());
    listenSelf((_, next) => _scheduleRenewal(next));
    ref.onDispose(() => _renewalTimer?.cancel());
    _watchForSilentFailures();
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
    final active =
        profiles.where((p) => p.id == saved.profileId).firstOrNull ??
        (profiles.isEmpty ? null : profiles.first);
    final restored = active?.id == saved.profileId
        ? _knownSelection(active, saved.selectionId)
        : null;
    if (!ref.mounted) return;
    state = ProfilesState(
      profiles: profiles,
      activeId: active?.id,
      selectedLocationId: restored ?? _firstLocation(active),
    );
  }

  static String? _knownSelection(Profile? p, String? id) {
    if (p == null || id == null) return null;
    if (ProxyGroup.isGroupId(id)) {
      return p.groups.any((g) => g.id == id) ? id : null;
    }
    return p.locations.any((l) => l.id == id) ? id : null;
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
      selectedLocationId: _firstLocation(p),
    );
    await syncTunnelConfig();
  }

  void _scheduleRenewal(ProfilesState next) {
    _renewalTimer?.cancel();
    final expiry = next.active?.amnezia?.expiries[next.selectionId];
    if (expiry == null) return;
    final delay = expiry
        .subtract(kAmneziaExpiryMargin)
        .difference(DateTime.now());
    _renewalTimer = Timer(
      delay.isNegative ? kReapplyMinGap : delay,
      syncTunnelConfig,
    );
  }

  Future<void> _renewServer(Profile p, String selection) {
    final key = (p.id, selection);
    if (_renewing == key) return _renewal!;
    _renewing = key;
    final future = _applyRenewal(p, selection);
    _renewal = future;
    return future.whenComplete(() {
      if (_renewal == future) {
        _renewal = null;
        _renewing = null;
        if (ref.mounted) _scheduleRenewal(state);
      }
    });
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
        !identical(state.active, before) ||
        state.selectionId != selection) {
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
        !identical(state.active, p) ||
        state.selectionId != selection ||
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

  Future<Profile> _resolveSelection(Profile p, String selectionId) async {
    final resolved = await renewSelection(p, selectionId);
    if (identical(resolved, p)) return p;
    await _replace(resolved);
    return resolved;
  }

  Future<void> _replace(Profile p) async {
    state = state.copyWith(
      profiles: [
        for (final existing in state.profiles)
          existing.id == p.id ? p : existing,
      ],
    );
    await ProfileStore.save(state.profiles);
  }

  String _selectionLabel(String selectionId) {
    for (final l in state.locations) {
      if (l.id == selectionId) return l.label;
    }
    return state.active?.name ?? '';
  }

  Profile? _byId(String id) {
    for (final p in state.profiles) {
      if (p.id == id) return p;
    }
    return null;
  }

  static String? _firstLocation(Profile? p) =>
      p == null || p.locations.isEmpty ? null : p.locations.first.id;

  Future<void> removeProfile(String id) async {
    await ready;
    final removed = _byId(id);
    if (removed != null) await configSourceFor(removed).dispose();
    final wasActive = id == state.activeId;
    final profiles = state.profiles.where((p) => p.id != id).toList();
    await ProfileStore.save(profiles);
    await ref.read(favoritesProvider.notifier).forgetProfile(id);
    if (!wasActive) {
      state = state.copyWith(profiles: profiles);
      return;
    }
    final newActive = profiles.isEmpty ? null : profiles.first;
    state = ProfilesState(
      profiles: profiles,
      activeId: newActive?.id,
      selectedLocationId: _firstLocation(newActive),
    );
    if (profiles.isEmpty) {
      await ref.read(vpnCoreProvider).removeSystemProfile();
      await ref.read(onDemandProvider.notifier).forget();
    } else {
      await syncTunnelConfig();
    }
  }

  Future<void> applyFromCloud(Map<String, dynamic> recipe) async {
    await ready;
    final id = recipe['id'] as String;
    if (recipe['token'] case final String token) {
      await ProfileStore.saveToken(id, token);
    }
    if (recipe['amnezia_key'] case final String key) {
      await ProfileStore.saveAmneziaKey(id, key);
    }
    final local = _byId(id);
    final next = profileFromRecipe(recipe, local);
    if (local == null) {
      state = state.copyWith(profiles: [...state.profiles, next]);
      await ProfileStore.save(state.profiles);
    } else {
      await _replace(next);
    }
    final sourceMoved =
        local == null ||
        local.serverUrl != next.serverUrl ||
        local.subscriptionUrl != next.subscriptionUrl;
    if (next.isRefreshable && sourceMoved) {
      unawaited(
        refreshProfile(id).then(
          (_) {},
          onError: (Object e) =>
              Log.e('synced configuration not refreshed', '$e'),
        ),
      );
      return;
    }
    if (local == null || id != state.active?.id) return;
    if (next.providerRuleListsEnabled && !local.providerRuleListsEnabled) {
      await RuleListStore.sync(_listsOf(next));
      ref.invalidate(providerRuleListsProvider(id));
      await _applySelection(
        undo: state.copyWith(
          profiles: [for (final p in state.profiles) p.id == id ? local : p],
        ),
      );
    } else if (next.ruleSetId != local.ruleSetId ||
        next.routingEnabled != local.routingEnabled ||
        next.providerRoutingEnabled != local.providerRoutingEnabled ||
        next.providerRuleListsEnabled != local.providerRuleListsEnabled) {
      await _applySelection();
    }
  }

  Future<void> setActive(String id) async {
    await ready;
    final p = _byId(id);
    final before = state;
    state = ProfilesState(
      profiles: state.profiles,
      activeId: id,
      selectedLocationId: _firstLocation(p),
    );
    final live = ref.read(vpnCoreProvider).status == VpnStatus.connected;
    await _applySelection(undo: live ? before : null, reissue: true);
  }

  Future<void> selectLocation(String id) async {
    final before = state;
    state = state.copyWith(selectedLocationId: id);
    await _applySelection(undo: before, reissue: true);
  }

  int _switchRun = 0;

  Future<void> _applySelection({
    ProfilesState? undo,
    bool reissue = false,
  }) async {
    final run = ++_switchRun;
    final core = ref.read(vpnCoreProvider);
    var p = state.active;
    final selection = state.selectionId;
    if (p == null || selection == null) return;
    final attempted = (state.activeId, state.selectedLocationId);

    bool current() =>
        ref.mounted &&
        run == _switchRun &&
        (state.activeId, state.selectedLocationId) == attempted;

    final original = p;
    state = state.copyWith(switching: true);
    try {
      p = await renewSelection(p, selection, force: reissue);
    } catch (e) {
      if (!current()) return;
      Log.e('issuing the selected server failed', '$e');
      state = state.copyWith(
        switching: false,
        notice: AppError(
          L10n.current.profilesCouldntGetServer(_selectionLabel(selection)),
          detail:
              describeError(e).detail ??
              L10n.current.profilesPreviousServerStillInUse,
        ),
      );
      await _undoSelection(undo, attempted, profile: true);
      return;
    }
    if (!current()) return;
    if (core.status != VpnStatus.connected) {
      if (!identical(original, p)) await _replace(p);
      if (!current()) return;
      state = state.copyWith(switching: false);
      await syncTunnelConfig();
      return;
    }
    try {
      final config = await buildNormConfig(p);
      if (!current()) return;
      await core.reload(config, selection);
      if (!current()) return;
      await _saveIssued(original, p, selection);
      if (!current()) return;
      _deferredPoll?.cancel();
      state = state.copyWith(switching: false);
    } catch (e) {
      if (!current()) return;
      Log.e('hot switch failed', '$e');
      state = state.copyWith(
        switching: false,
        error: AppError(
          L10n.current.profilesCouldntSwitch,
          detail: L10n.current.profilesCouldntSwitchDetail,
        ),
      );
      await _undoSelection(undo, attempted, profile: true);
    }
  }

  Future<void> _undoSelection(
    ProfilesState? undo,
    (String?, String?) attempted, {
    bool profile = false,
  }) async {
    if (undo == null ||
        (state.activeId, state.selectedLocationId) != attempted) {
      return;
    }
    final previous = profile ? undo.active : null;
    state = ProfilesState(
      profiles: [
        for (final p in state.profiles) p.id == previous?.id ? previous! : p,
      ],
      activeId: undo.activeId,
      selectedLocationId: undo.selectedLocationId,
      loading: state.loading,
      switching: state.switching,
      error: state.error,
      notice: state.notice,
    );
    if (previous != null) await ProfileStore.save(state.profiles);
  }

  Future<Profile> refreshActive() async {
    final p = state.active;
    if (p == null) throw StateError('no active profile');
    return refreshProfile(p.id);
  }

  @visibleForTesting
  static Profile mergeRefreshed(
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

  final _refreshes = <String, Future<Profile>>{};

  Future<Profile> refreshProfile(String id) => _refreshes.putIfAbsent(
    id,
    () => _refreshProfile(id).whenComplete(() {
      _refreshes.remove(id);
    }),
  );

  Future<Profile> _refreshProfile(String id) async {
    await ready;
    final p = _byId(id);
    if (p == null) throw StateError('unknown profile $id');
    final lists = _activeLists(p);
    final priorRevision = await _listRevision(lists);
    final updated = await configSourceFor(p).refresh();
    if (identical(updated, p)) return p;
    if (priorRevision != await _listRevision(_activeLists(updated))) {
      _pendingLists.add(id);
    }
    final current = _byId(id);
    if (current == null) return updated;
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
      if (!accepted || !ref.mounted || !identical(_byId(id), current)) {
        return current;
      }
    }
    _pendingLists.remove(id);
    await _replace(merged);
    await RuleListStore.prune(_liveRuleLists());
    if (id == state.activeId &&
        (!live || current.type == ProfileType.amnezia)) {
      await syncTunnelConfig();
    }
    return _byId(id) ?? merged;
  }

  Future<void> setRefreshHours(String profileId, int? hours) async {
    await ready;
    final p = _byId(profileId);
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
    final p = _byId(profileId);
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
    if (_byId(profileId)?.subscriptionRules != enabled) return false;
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
    final p = _byId(profileId);
    if (p == null) return;
    if (enabled) {
      await RuleListStore.sync(_listsOf(p));
      ref.invalidate(providerRuleListsProvider(profileId));
    }
    await _updateRouting(
      profileId,
      (p) => p.copyWith(providerRuleListsEnabled: enabled),
    );
  }

  static List<RuleList> _activeLists(Profile p) {
    if (!p.providerRuleListsEnabled) return const [];
    if (p.usesSubscriptionRules) return p.plan!.lists;
    if (p.routing != null || !p.providerRoutingEnabled) return const [];
    return p.providerRouting?.lists ?? const [];
  }

  static Future<String> _listRevision(List<RuleList> lists) async {
    if (lists.isEmpty) return '';
    return RuleListStore.revision(await RuleListStore.availablePaths(lists));
  }

  final _pendingLists = <String>{};

  Future<List<RuleListStatus>> syncRuleLists(String profileId) async {
    await ready;
    final profile = _byId(profileId);
    if (profile == null) return const [];
    final lists = _listsOf(profile);
    if (lists.isEmpty) return const [];
    final activeLists = _activeLists(profile);
    final before = await _listRevision(activeLists);
    final status = await RuleListStore.sync(lists);
    ref.invalidate(providerRuleListsProvider(profileId));
    final changed = before != await _listRevision(activeLists);
    final p = state.active;
    if (p != null &&
        p.id == profileId &&
        state.activeId == profileId &&
        _activeLists(p).isNotEmpty &&
        (_pendingLists.contains(profileId) || changed)) {
      _pendingLists.add(profileId);
      await _applySelection();
      if (state.activeId == profileId &&
          state.error == null &&
          state.notice == null) {
        _pendingLists.remove(profileId);
      }
    }
    return status;
  }

  Future<void> _completeLists(String profileId, VpnCore core) async {
    final lists = _byId(profileId)?.plan?.lists ?? const <RuleList>[];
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
          .timeout(
            kListsWaitForTunnel,
            onTimeout: () => VpnStatus.disconnected,
          );
      if (up != VpnStatus.connected) return;
    }
    Log.i('rule lists: $missing missing, downloading with the tunnel up');
    await syncRuleLists(profileId);
  }

  Iterable<RuleList> _liveRuleLists() => state.profiles.expand(_listsOf);

  static List<RuleList> _listsOf(Profile? p) => [
    ...?p?.providerRouting?.lists,
    ...?p?.plan?.lists,
  ];

  Future<void> _updateRouting(
    String profileId,
    Profile Function(Profile) change,
  ) async {
    await ready;
    final p = _byId(profileId);
    if (p == null) return;
    final before = state;
    await _replace(change(p));
    if (profileId == state.activeId) await _applySelection(undo: before);
  }

  Future<void>? _connecting;
  int _connectRun = 0;
  bool _tunnelRequested = false;

  Future<void> connect() {
    final running = _connecting;
    if (running != null) return running;
    late final Future<void> attempt;
    attempt = _connect().whenComplete(() {
      if (identical(_connecting, attempt)) _connecting = null;
    });
    return _connecting = attempt;
  }

  Future<void> _connect() async {
    final run = ++_connectRun;
    bool cancelled() => !ref.mounted || run != _connectRun;
    _tunnelRequested = false;
    _stopExpected = false;
    state = state.copyWith(error: null, preparing: true);
    await ready;
    if (cancelled()) return;
    final core = ref.read(vpnCoreProvider);
    try {
      var p = state.active;
      if (p == null) {
        state = state.copyWith(
          error: AppError(
            L10n.current.statusNoConfiguration,
            detail: L10n.current.profilesNoConfigurationDetail,
          ),
        );
        return;
      }
      if (configSourceFor(p).refreshBeforeConnect) {
        p = await refreshActive();
        if (cancelled() || state.active?.id != p.id) return;
      }
      if (p.account != null && !p.account!.canConnect) {
        state = state.copyWith(error: describeAccountStatus(p.account!.status));
        return;
      }
      final selection = state.selectionId;
      if (selection == null) {
        state = state.copyWith(
          error: AppError(
            L10n.current.profilesNoServers,
            detail: L10n.current.profilesNoServersDetail,
          ),
        );
        return;
      }
      final profileId = p.id;
      bool stale() =>
          cancelled() ||
          state.active?.id != profileId ||
          state.selectionId != selection;
      p = await _resolveSelection(p, selection);
      if (stale()) return;
      final config = await buildNormConfig(p);
      if (stale()) return;
      await core.load(config);
      if (stale()) return;
      _tunnelRequested = true;
      await core.connect(selection);
      if (cancelled()) return;
      await _tunnelTakesOver(core);
      if (cancelled()) return;
      _lastReapply = DateTime.now();
      _deferredPoll?.cancel();
      await ref.read(onDemandProvider.notifier).onConnected();
      if (p.usesSubscriptionRules) unawaited(_completeLists(p.id, core));
    } catch (e) {
      if (cancelled()) return;
      Log.e('connect failed', '$e');
      state = state.copyWith(
        preparing: false,
        error: describeError(e, subject: state.selectedLocation?.label),
      );
    } finally {
      if (!cancelled() && state.preparing) {
        state = state.copyWith(
          preparing: false,
          error: state.error,
          notice: state.notice,
        );
      }
    }
  }

  Future<void> _tunnelTakesOver(VpnCore core) async {
    if (core.status != VpnStatus.disconnected) return;
    await core
        .statusStream()
        .firstWhere((s) => s != VpnStatus.disconnected)
        .timeout(kTunnelStartGrace, onTimeout: () => VpnStatus.disconnected);
  }

  void clearError() => state = state.copyWith(error: null);

  void clearNotice() => state = state.copyWith(notice: null);

  Future<void> disconnect() async {
    if (state.preparing) {
      _connectRun++;
      _connecting = null;
      AmneziaGateway.cancelRunning();
      state = state.copyWith(preparing: false, notice: state.notice);
      if (!_tunnelRequested) {
        Log.i('connect cancelled before the tunnel was asked to start');
        return;
      }
      Log.i('connect cancelled after the tunnel was asked to start');
    }
    _stopExpected = true;
    await Future.wait([
      ref.read(onDemandProvider.notifier).pause(),
      ref.read(vpnCoreProvider).disconnect(),
    ]);
  }

  void _watchForSilentFailures() {
    final core = ref.read(vpnCoreProvider);
    var previous = core.status;
    _statusSub = core.statusStream().listen((status) async {
      final wasComing = previous != VpnStatus.disconnected;
      previous = status;
      if (status != VpnStatus.disconnected || !wasComing) return;
      if (_stopExpected) {
        _stopExpected = false;
        return;
      }
      final reason = await core.lastDisconnectError();
      if (!ref.mounted || reason.isEmpty) return;
      Log.e('tunnel stopped on its own', reason);
      state = state.copyWith(
        error: AppError(L10n.current.profilesTunnelStopped, detail: reason),
      );
    });
    ref.onDispose(() => _statusSub?.cancel());
  }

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

  Future<void> reapplyTunnelConfig() async {
    final core = ref.read(vpnCoreProvider);
    final p = state.active;
    final selection = state.selectionId;
    if (core.status != VpnStatus.connected || p == null || selection == null) {
      return syncTunnelConfig();
    }
    state = state.copyWith(switching: true);
    try {
      final resolved = await renewSelection(p, selection);
      await core.reload(await buildNormConfig(resolved), selection);
      await _saveIssued(p, resolved, selection);
      state = state.copyWith(switching: false);
    } catch (e) {
      Log.e('applying settings to the live tunnel failed', '$e');
      state = state.copyWith(
        switching: false,
        error: AppError(
          L10n.current.profilesCouldntSwitch,
          detail: L10n.current.profilesCouldntSwitchDetail,
        ),
      );
    }
  }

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
          await _renewServer(p, selection);
        }
        return;
      }
      if (state.switching) return;
      final config = await buildNormConfig(p);
      if (!ref.mounted ||
          state.switching ||
          !identical(state.active, p) ||
          state.selectionId != selection) {
        return;
      }
      await ref.read(vpnCoreProvider).syncConfig(config, selection);
    } catch (e) {
      Log.e('tunnel config sync failed', '$e');
    }
  }

  Future<NormConfig> effectiveConfig(Profile p) async {
    final selection = state.selectionId;
    final resolved =
        selection == null ||
            ref.read(vpnCoreProvider).status == VpnStatus.connected
        ? p
        : await _resolveSelection(p, selection);
    return buildNormConfig(resolved);
  }

  Future<void> _poll() async {
    final p = state.active;
    if (p == null || !p.isRefreshable) return;
    if (!isDueForRefresh(p)) return;
    try {
      await refreshActive();
    } catch (e) {
      Log.e('profile poll failed', '$e');
    }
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
    final gone =
        !after.usesSubscriptionRules &&
        (ProxyGroup.isGroupId(locId)
            ? after.groups.every((g) => g.id != locId)
            : after.locations.every((l) => l.id != locId));
    if (gone) {
      Log.i('poll: connected server no longer offered — tunnel left running');
      return false;
    }

    String policy(Profile p) => jsonEncode([
      p.dns,
      p.usesSubscriptionRules,
      if (!p.usesSubscriptionRules)
        (p.routing ?? (p.providerRoutingEnabled ? p.providerRouting : null))
            ?.toJson(),
    ]);
    final routingDiff = policy(before) != policy(after);
    final proxyDiff =
        jsonEncode(_proxyOf(before, locId)) !=
        jsonEncode(_proxyOf(after, locId));
    final planDiff =
        after.usesSubscriptionRules &&
        (jsonEncode(before.plan?.toJson()) !=
                jsonEncode(after.plan?.toJson()) ||
            jsonEncode(before.locations.map((l) => l.proxy).toList()) !=
                jsonEncode(after.locations.map((l) => l.proxy).toList()));
    if (!routingDiff &&
        !proxyDiff &&
        !planDiff &&
        !_pendingLists.contains(before.id)) {
      return true;
    }
    final remaining = kReapplyMinGap - DateTime.now().difference(_lastReapply);
    if (remaining > Duration.zero) {
      _deferredPoll?.cancel();
      _deferredPoll = Timer(remaining, () async {
        if (!ref.mounted ||
            state.activeId != before.id ||
            core.status != VpnStatus.connected) {
          return;
        }
        try {
          await refreshActive();
        } catch (e) {
          Log.e('deferred profile poll failed', '$e');
        }
      });
      return false;
    }
    final active = state.active;
    final config = await buildNormConfig(after);
    if (!ref.mounted ||
        !identical(state.active, active) ||
        state.selectionId != locId ||
        state.switching ||
        core.status != VpnStatus.connected) {
      return false;
    }
    Log.i('poll: active config changed — hot-reloading to apply');
    await core.reload(config, locId);
    _lastReapply = DateTime.now();
    _deferredPoll?.cancel();
    return true;
  }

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
