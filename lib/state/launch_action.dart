import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/vpn/network_extension_core.dart';
import '../core/parsers/qr_payload.dart';

const kLaunchServerPicker = 'server_picker';

String? importLinkIn(List<String> arguments) {
  for (final argument in arguments) {
    if (subscriptionInImportLink(argument) != null) return argument;
  }
  return null;
}

class LaunchActionController extends Notifier<String?> {
  LaunchActionController([this._initial]);

  final String? _initial;

  @override
  String? build() => _initial;

  Future<void> check() async {
    final String? action;
    try {
      action = await NetworkExtensionCore.control.invoke<String>(
        'take_launch_action',
      );
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    if (action != null && ref.mounted) state = action;
  }

  void consume() => state = null;

  void take(String action) => state = action;
}

final launchActionProvider = NotifierProvider<LaunchActionController, String?>(
  LaunchActionController.new,
);
