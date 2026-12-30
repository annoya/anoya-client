import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/vpn/vpn_core.dart';
import '../profiles/profiles_controller.dart';
import '../providers.dart';

class SessionState {
  const SessionState({
    this.status = VpnStatus.disconnected,
    this.startedAt,
    this.disconnectError,
  });

  final VpnStatus status;

  final DateTime? startedAt;
  final String? disconnectError;

  bool get connected => status == VpnStatus.connected;
  bool get busy =>
      status == VpnStatus.connected || status == VpnStatus.connecting;
}

class SessionController extends Notifier<SessionState> {
  int _revision = 0;
  bool _stopExpected = false;

  @override
  SessionState build() {
    final core = ref.watch(vpnCoreProvider);
    final sub = core.statusStream().listen(_onStatus);
    ref.onDispose(() {
      _revision++;
      sub.cancel();
    });
    _stopExpected = false;
    final status = core.status;
    if (status == VpnStatus.connected) unawaited(_readStartTime(++_revision));
    return SessionState(
      status: status,
      startedAt: status == VpnStatus.connected ? DateTime.now() : null,
    );
  }

  void refreshClock() {
    if (state.connected) unawaited(_readStartTime(++_revision));
  }

  void beginConnect() {
    _revision++;
    _stopExpected = false;
  }

  void expectStop() {
    _revision++;
    _stopExpected = true;
  }

  void _onStatus(VpnStatus status) {
    final previous = state.status;
    if (status == VpnStatus.disconnected && previous == status) return;
    final revision = ++_revision;
    if (status == VpnStatus.connected) {
      state = SessionState(
        status: status,
        startedAt: state.startedAt ?? DateTime.now(),
      );
      unawaited(_readStartTime(revision));
      return;
    }
    state = SessionState(status: status);
    if (status != VpnStatus.disconnected) return;
    if (_stopExpected) {
      _stopExpected = false;
      return;
    }
    unawaited(_readDisconnectError(revision));
  }

  Future<void> _readDisconnectError(int revision) async {
    final reason = await ref.read(vpnCoreProvider).lastDisconnectError();
    if (!ref.mounted || revision != _revision || reason.isEmpty) return;
    state = SessionState(
      status: VpnStatus.disconnected,
      disconnectError: reason,
    );
  }

  Future<void> _readStartTime(int revision) async {
    final since = await ref.read(vpnCoreProvider).connectedSince();
    if (!ref.mounted ||
        revision != _revision ||
        since == null ||
        !state.connected) {
      return;
    }
    final known = state.startedAt;
    if (known != null &&
        known.difference(since).abs() < const Duration(seconds: 1)) {
      return;
    }
    state = SessionState(status: state.status, startedAt: since);
  }
}

final tunnelSessionProvider = NotifierProvider<SessionController, SessionState>(
  SessionController.new,
);

final sessionProvider = Provider<SessionState>((ref) {
  final session = ref.watch(tunnelSessionProvider);
  final preparing = ref.watch(
    profilesControllerProvider.select((s) => s.preparing),
  );
  if (preparing && session.status == VpnStatus.disconnected) {
    return const SessionState(status: VpnStatus.connecting);
  }
  return session;
});

String sessionClock(DateTime? startedAt) {
  if (startedAt == null) return '';
  final d = DateTime.now().difference(startedAt);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}
