import 'dart:async';

import '../../core/log.dart';
import '../../core/profiles/profile.dart';

const kConfigPollInterval = kMinRefreshGap;
const kReapplyMinGap = Duration(minutes: 1);

final class ProfilePolling {
  ProfilePolling({
    required this.activeProfile,
    required this.refreshActive,
    this.now = DateTime.now,
  });

  final Profile? Function() activeProfile;
  final Future<void> Function() refreshActive;
  final DateTime Function() now;

  Timer? _periodic;
  Timer? _deferred;
  DateTime? _lastApplied;

  void start() {
    _periodic?.cancel();
    _periodic = Timer.periodic(kConfigPollInterval, (_) {
      final profile = activeProfile();
      if (profile == null || !profile.isRefreshable) return;
      if (isDueForRefresh(profile, now: now())) {
        unawaited(_refresh('profile poll failed'));
      }
    });
  }

  void markApplied() {
    _lastApplied = now();
    cancelDeferred();
  }

  bool deferIfNeeded({required bool Function() stillCurrent}) {
    final last = _lastApplied;
    if (last == null) return false;
    final remaining = kReapplyMinGap - now().difference(last);
    if (remaining <= Duration.zero) return false;
    cancelDeferred();
    _deferred = Timer(remaining, () {
      if (stillCurrent()) unawaited(_refresh('deferred profile poll failed'));
    });
    return true;
  }

  Future<void> _refresh(String failure) async {
    try {
      await refreshActive();
    } catch (e) {
      Log.e(failure, '$e');
    }
  }

  void cancelDeferred() => _deferred?.cancel();

  void dispose() {
    _periodic?.cancel();
    cancelDeferred();
  }
}
