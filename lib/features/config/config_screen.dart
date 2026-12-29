import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ds.dart';
import '../../core/profiles/profile.dart';
import '../../state/profiles/profiles_controller.dart';
import 'amnezia_config_screen.dart';
import 'link_config_screen.dart';
import 'selfhosted_config_screen.dart';
import 'subscription_config_screen.dart';

export 'config_parts.dart' show profileIcon, profileKind;

class ConfigScreen extends ConsumerWidget {
  const ConfigScreen({super.key, required this.profileId});

  final String profileId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(profilesControllerProvider);
    Profile? profile;
    for (final p in st.profiles) {
      if (p.id == profileId) profile = p;
    }
    if (profile == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop();
        }
      });
      return const DsPage();
    }
    final isActive = st.activeId == profile.id;
    return switch (profile.type) {
      ProfileType.selfhosted => SelfhostedConfigScreen(
        profile: profile,
        isActive: isActive,
      ),
      ProfileType.subscription => SubscriptionConfigScreen(
        profile: profile,
        isActive: isActive,
      ),
      ProfileType.amnezia => AmneziaConfigScreen(
        profile: profile,
        isActive: isActive,
      ),
      ProfileType.link => LinkConfigScreen(
        profile: profile,
        isActive: isActive,
      ),
    };
  }
}
