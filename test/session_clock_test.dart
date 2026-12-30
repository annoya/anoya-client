import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/vpn/vpn_core.dart';
import 'package:anoya/state/providers.dart';
import 'package:anoya/state/vpn/session.dart';

void main() {
  Future<SessionState> settle(ProviderContainer c) async {
    DateTime? last;
    for (var i = 0; i < 200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final now = c.read(sessionProvider).startedAt;
      if (i > 2 && now == last) break;
      last = now;
    }
    return c.read(sessionProvider);
  }

  test('a tunnel already up is timed from when the system raised it', () async {
    final since = DateTime.now().subtract(const Duration(hours: 3));
    final c = ProviderContainer(
      overrides: [
        vpnCoreProvider.overrideWithValue(_Core(VpnStatus.connected, since)),
      ],
    );
    addTearDown(c.dispose);

    final s = await settle(c);
    expect(
      s.startedAt!.difference(since).abs(),
      lessThan(const Duration(seconds: 1)),
    );
    expect(
      sessionClock(s.startedAt),
      startsWith('03:'),
      reason: 'opening the app is not when the tunnel came up',
    );
  });

  test(
    'resume picks up a new system start time without a status event',
    () async {
      final old = Completer<DateTime?>();
      final since = DateTime.now().subtract(const Duration(minutes: 5));
      final core = _Core(VpnStatus.connected, since)..pending = old;
      final c = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(c.dispose);
      final session = c.read(tunnelSessionProvider.notifier);
      core.pending = null;
      session.refreshClock();
      await pumpEventQueue();
      expect(c.read(tunnelSessionProvider).startedAt, since);
      old.complete(since.subtract(const Duration(hours: 2)));
      await pumpEventQueue();
      expect(c.read(tunnelSessionProvider).startedAt, since);
    },
  );

  test('a previous session cannot replace the new connection time', () async {
    final old = Completer<DateTime?>();
    final since = DateTime.now().subtract(const Duration(minutes: 5));
    final core = _Core(VpnStatus.connected, since)..pending = old;
    final c = ProviderContainer(
      overrides: [vpnCoreProvider.overrideWithValue(core)],
    );
    addTearDown(c.dispose);
    c.read(sessionProvider);
    core.pending = null;
    core.emit(VpnStatus.disconnected);
    core.emit(VpnStatus.connected);
    await pumpEventQueue();
    old.complete(since.subtract(const Duration(hours: 2)));
    await pumpEventQueue();
    expect(c.read(sessionProvider).startedAt, since);
  });

  test('a platform with no answer keeps the app’s own sighting', () async {
    final c = ProviderContainer(
      overrides: [
        vpnCoreProvider.overrideWithValue(_Core(VpnStatus.connected, null)),
      ],
    );
    addTearDown(c.dispose);

    final s = await settle(c);
    expect(s.startedAt, isNotNull);
    expect(sessionClock(s.startedAt), startsWith('00:00:'));
  });

  test('the status is not held up waiting for the answer', () async {
    final core = _Core(VpnStatus.connected, DateTime.now(), slow: true);
    final c = ProviderContainer(
      overrides: [vpnCoreProvider.overrideWithValue(core)],
    );
    addTearDown(c.dispose);
    expect(c.read(sessionProvider).status, VpnStatus.connected);
  });

  test(
    'a session that ended before the answer arrived does not get a clock',
    () async {
      final core = _Core(VpnStatus.connected, DateTime.now(), slow: true);
      final c = ProviderContainer(
        overrides: [vpnCoreProvider.overrideWithValue(core)],
      );
      addTearDown(c.dispose);
      c.read(sessionProvider);
      core.emit(VpnStatus.disconnected);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(c.read(sessionProvider).startedAt, isNull);
    },
  );
}

class _Core extends VpnCore {
  _Core(this._status, this._since, {this.slow = false});
  final VpnStatus _status;
  final DateTime? _since;
  final bool slow;
  Completer<DateTime?>? pending;
  final _statuses = StreamController<VpnStatus>.broadcast();

  void emit(VpnStatus s) => _statuses.add(s);

  @override
  VpnStatus get status => _status;

  @override
  Stream<VpnStatus> statusStream() => _statuses.stream;

  @override
  Future<DateTime?> connectedSince() async {
    if (pending != null) return pending!.future;
    if (slow) await Future<void>.delayed(const Duration(milliseconds: 60));
    return _since;
  }

  @override
  Future<void> load(NormConfig config) async {}

  @override
  Future<void> connect(String locationId) async {}

  @override
  Future<void> disconnect() async {}
}
