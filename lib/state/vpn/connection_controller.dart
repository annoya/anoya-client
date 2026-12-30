part of '../profiles/profiles_controller.dart';

final class ConnectionController {
  ConnectionController._(this._profiles, this.ref, this._read, this._publish);

  final ProfilesController _profiles;
  final Ref ref;
  final ProfilesState Function() _read;
  final void Function(ProfilesState) _publish;

  ProfilesState get state => _read();
  set state(ProfilesState next) => _publish(next);

  Future<void>? _connecting;
  int _connectRun = 0;
  bool _tunnelRequested = false;

  Future<void> connect(Future<void> ready) {
    final running = _connecting;
    if (running != null) return running;
    late final Future<void> attempt;
    attempt = _connect(ready).whenComplete(() {
      if (identical(_connecting, attempt)) _connecting = null;
    });
    return _connecting = attempt;
  }

  Future<void> _connect(Future<void> ready) async {
    final run = ++_connectRun;
    bool cancelled() => !ref.mounted || run != _connectRun;
    _tunnelRequested = false;
    ref.read(tunnelSessionProvider.notifier).beginConnect();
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
        p = await _profiles.refreshActive();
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
      bool stale() => cancelled() || !state.matchesSelection(p, selection);
      final resolved = await _profiles.renewSelection(p, selection);
      if (stale()) return;
      if (!identical(resolved, p)) {
        p = resolved;
        await _profiles._replace(p);
        if (stale()) return;
      }
      final config = await buildNormConfig(p);
      if (stale()) return;
      await core.load(config);
      if (stale()) return;
      _tunnelRequested = true;
      await core.connect(selection);
      if (cancelled()) return;
      await _tunnelTakesOver(core);
      if (cancelled()) return;
      _profiles._polling.markApplied();
      await ref.read(onDemandProvider.notifier).onConnected();
      if (cancelled()) return;
      if (p.usesSubscriptionRules) {
        unawaited(
          syncMissingPlanLists(
            state.profileById(p.id),
            core,
            _profiles.syncRuleLists,
          ),
        );
      }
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

  Future<void> disconnect() async {
    cancelSwitch();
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
    ref.read(tunnelSessionProvider.notifier).expectStop();
    await Future.wait([
      ref.read(onDemandProvider.notifier).pause(),
      ref.read(vpnCoreProvider).disconnect(),
    ]);
  }

  int _switchRun = 0;

  void cancelSwitch() {
    _switchRun++;
    if (state.switching) {
      state = state.copyWith(
        switching: false,
        error: state.error,
        notice: state.notice,
      );
    }
  }

  Future<void> applySelection({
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
      p = await _profiles.renewSelection(p, selection, force: reissue);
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
      await _undoSelection(undo, attempted, original);
      return;
    }
    if (!current()) return;
    if (!state.matchesSelection(original, selection)) {
      _reportSwitchFailure();
      await _undoSelection(undo, attempted, original);
      return;
    }
    if (core.status != VpnStatus.connected) {
      if (!identical(original, p)) await _profiles._replace(p);
      if (!current()) return;
      state = state.copyWith(switching: false);
      await _profiles.syncTunnelConfig();
      return;
    }
    try {
      final config = await buildNormConfig(p);
      if (!current()) return;
      if (!state.matchesSelection(original, selection) ||
          core.status != VpnStatus.connected) {
        _reportSwitchFailure();
        await _undoSelection(undo, attempted, original);
        return;
      }
      await core.reload(config, selection);
      if (!current()) return;
      await _profiles._saveIssued(original, p, selection);
      if (!current()) return;
      _profiles._polling.cancelDeferred();
      state = state.copyWith(switching: false);
    } catch (e) {
      if (!current()) return;
      Log.e('hot switch failed', '$e');
      _reportSwitchFailure();
      await _undoSelection(undo, attempted, original);
    }
  }

  void _reportSwitchFailure() {
    state = state.copyWith(
      switching: false,
      error: AppError(
        L10n.current.profilesCouldntSwitch,
        detail: L10n.current.profilesCouldntSwitchDetail,
      ),
    );
  }

  Future<void> _undoSelection(
    ProfilesState? undo,
    (String?, String?) attempted,
    Profile original,
  ) async {
    if (undo == null ||
        (state.activeId, state.selectedLocationId) != attempted) {
      return;
    }
    final previous = undo.active;
    final restoreProfile =
        previous != null &&
        previous.id == original.id &&
        !identical(previous, original) &&
        identical(state.active, original);
    state = ProfilesState(
      profiles: restoreProfile
          ? state.profilesReplacing(previous)
          : state.profiles,
      activeId: undo.activeId,
      selectedLocationId: undo.selectedLocationId,
      loading: state.loading,
      switching: state.switching,
      error: state.error,
      notice: state.notice,
    );
    if (restoreProfile) await ProfileStore.save(state.profiles);
  }

  String _selectionLabel(String selectionId) {
    for (final l in state.locations) {
      if (l.id == selectionId) return l.label;
    }
    return state.active?.name ?? '';
  }

  Future<void> reapplyTunnelConfig() async {
    final core = ref.read(vpnCoreProvider);
    final p = state.active;
    final selection = state.selectionId;
    if (core.status != VpnStatus.connected || p == null || selection == null) {
      return _profiles.syncTunnelConfig();
    }
    final run = ++_switchRun;
    bool current() =>
        ref.mounted &&
        run == _switchRun &&
        state.matchesSelection(p, selection) &&
        core.status == VpnStatus.connected;
    state = state.copyWith(switching: true);
    try {
      final resolved = await _profiles.renewSelection(p, selection);
      if (!current()) return;
      final config = await buildNormConfig(resolved);
      if (!current()) return;
      await core.reload(config, selection);
      if (!current()) return;
      await _profiles._saveIssued(p, resolved, selection);
    } catch (e) {
      if (!current()) return;
      Log.e('applying settings to the live tunnel failed', '$e');
      _reportSwitchFailure();
    } finally {
      if (ref.mounted && run == _switchRun && state.switching) {
        state = state.copyWith(switching: false);
      }
    }
  }
}
