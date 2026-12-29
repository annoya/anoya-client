import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ds.dart';
import '../../core/profiles/profile.dart';
import '../../core/theme.dart';
import '../../l10n/l10n.dart';
import '../dns_screen.dart';

class NamesSection extends ConsumerWidget {
  const NamesSection({super.key, required this.profile});

  final Profile profile;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plan = dnsPlanForProfile(ref, profile);
    final first = plan.resolvers.first;
    final l10n = context.l10n;
    final more = plan.resolvers.length - 1;

    return DsGroup(
      caption: l10n.dnsTitle,
      children: [
        DsRow(
          glyph: Glyph.globe,
          title: l10n.dnsTitle,
          subtitle:
              l10n.configDnsSummary(_host(first.address), first.routing) +
              (more > 0 ? l10n.configDnsMore(more) : ''),
          trailing: [
            if (plan.dropped.isNotEmpty)
              Text(
                l10n.configDnsDropped(plan.dropped.length),
                style: DsType.small.copyWith(color: context.ds.destructive),
              ),
            const DsChevron(),
          ],
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => DnsScreen(profile: profile)),
          ),
        ),
      ],
    );
  }

  String _host(String address) {
    final at = address.indexOf('://');
    if (at < 0) return address;
    return Uri.tryParse(address)?.host ?? address.substring(at + 3);
  }
}
