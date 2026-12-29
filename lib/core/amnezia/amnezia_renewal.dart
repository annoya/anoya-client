import 'dart:async';

import '../profiles/profile.dart';
import 'amnezia_source.dart';

final class AmneziaRenewal {
  AmneziaRenewal({required this.onDue, required this.apply});

  final Future<void> Function() onDue;
  final Future<void> Function(Profile, String) apply;

  Timer? _timer;
  DateTime? _expiry;
  ({String profileId, String selection, Future<void> result})? _pending;

  void schedule(DateTime? expiry) {
    _timer?.cancel();
    _expiry = expiry;
    if (expiry == null) return;
    final delay = expiry
        .subtract(kAmneziaExpiryMargin)
        .difference(DateTime.now());
    _timer = Timer(
      delay.isNegative ? const Duration(minutes: 1) : delay,
      onDue,
    );
  }

  Future<void> renew(Profile profile, String selection) {
    final pending = _pending;
    if (pending != null &&
        pending.profileId == profile.id &&
        pending.selection == selection) {
      return pending.result;
    }
    late final Future<void> result;
    result = apply(profile, selection).whenComplete(() {
      if (_pending?.result != result) return;
      _pending = null;
      schedule(_expiry);
    });
    _pending = (profileId: profile.id, selection: selection, result: result);
    return result;
  }

  void dispose() {
    _timer?.cancel();
    _pending = null;
  }
}
