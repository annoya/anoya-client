import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/json_file_store.dart';
import '../../core/win_login_item.dart';
import '../providers.dart';
import '../ready_gate.dart';
import 'system_settings_queue.dart';

class AutoConnectController extends Notifier<bool> with ReadyGate {
  static final _store = JsonFileStore('auto_connect.json');

  final _system = SystemSettingsQueue();

  @override
  bool build() {
    ready = _load();
    return false;
  }

  Future<void> _load() async {
    final on = await _store.load<bool>(
      (j) => (j as Map)['enabled'] as bool? ?? false,
      false,
    );
    if (!ref.mounted) return;
    state = on;
    await _applyToSystem();
  }

  Future<void> set(bool enabled) async {
    await ready;
    if (!ref.mounted) return;
    state = enabled;
    await _store.save({'enabled': enabled});
    if (!ref.mounted || state != enabled) return;
    await _system.run(_applyToSystem);
  }

  Future<void> _applyToSystem() async {
    if (!ref.mounted) return;
    final enabled = state;
    await ref.read(vpnCoreProvider).setAutoConnect(enabled);
    if (ref.mounted && state == enabled) setStartsAtLogin(enabled);
  }
}

final autoConnectProvider = NotifierProvider<AutoConnectController, bool>(
  AutoConnectController.new,
);
