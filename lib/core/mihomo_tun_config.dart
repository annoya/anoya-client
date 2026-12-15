import 'dart:convert';

import 'clash_plan.dart';
import 'corp_domains.dart';
import 'dns_plan.dart';
import 'engine_config_text.dart';
import 'geosite_lists.dart';
import 'log.dart';
import 'routing_prefs.dart';
import 'norm_config.dart';

String mihomoTunConfigYaml(
  Location location, {
  ProxyGroup? group,
  List<Location> members = const [],
  ClashPlan? clashPlan,
  Map<String, String> planChoices = const {},
  List<Location> planLocations = const [],
  Routing? routing,
  List<String> dns = const [],
  String defaultDns = kFallbackNameserver,
  List<CorpDomains> corpDomains = const [],
  String localDns = '',
  String? listRevision,
  Map<String, String> listPaths = const {},
  Map<String, GeositeFiles> geositeFiles = const {},
  bool collectLogs = true,
  bool autoDetectInterface = true,
  bool processNamesNeedExe = false,
  String? device,
  bool strictRoute = false,
  String? dnsDecoy,
  int mtu = kTunMtu,
  String probeUrl = '',
  Duration probeTimeout = const Duration(seconds: 5),
}) {
  final proxyLines = <String>[];
  final groupLines = <String>[];
  final rendered = <Map<String, dynamic>>[];
  final String entry;
  final geosite = _Geosite(geositeFiles);
  final parts = clashPlan == null
      ? null
      : _planParts(
          clashPlan,
          planLocations,
          planChoices,
          listPaths,
          geosite,
          lanDirect: routing?.rules.any(kLanDirectRules.contains) ?? false,
        );
  if (parts != null) {
    proxyLines.addAll(parts.proxies);
    groupLines.addAll(parts.groups);
    entry = parts.entry;
  } else if (group == null) {
    rendered.add(_mihomoProxy(location));
    rendered.addAll(_dialersOf(rendered, planLocations));
    for (final p in rendered) {
      proxyLines.addAll(_emitProxy(p));
    }
    entry = 'proxy';
  } else {
    for (var i = 0; i < members.length; i++) {
      rendered.add({..._mihomoProxy(members[i]), 'name': 'p$i'});
    }
    rendered.addAll(_dialersOf(rendered, planLocations));
    for (final p in rendered) {
      proxyLines.addAll(_emitProxy(p));
    }
    groupLines.addAll(
      _emitGroup(group, kGroupName, [
        for (var i = 0; i < members.length; i++) 'p$i',
      ]),
    );
    entry = kGroupName;
  }
  final shape = parts == null
      ? engineShape(location, group: group, members: members)
      : (outbounds: parts.outbounds, carriesUdp: parts.carriesUdp);
  final plan = dnsPlanFor(
    aliases: _groupAliases(clashPlan),
    dns: dns,
    outbounds: shape.outbounds,
    carriesUdp: shape.carriesUdp,
    fallback: defaultDns,
  );
  final corpServers = {
    for (final c in corpDomains)
      for (final d in c.domains) '+.$d': c.server,
  };
  final direct = localDns.isEmpty
      ? const <String>[]
      : {
          ..._directNames(routing, listPaths, geosite),
          ...?parts?.directNames,
        }.toList();
  final dnsPolicy = {
    ...corpServers,
    for (final d in direct)
      if (!corpServers.containsKey(d)) d: localDns,
  };
  final ruleLines = _routingRuleLines(
    routing,
    listPaths,
    processNamesNeedExe,
    geosite,
    privateRoutes: parts?.privateRoutes ?? const [],
    guardUdp: !shape.carriesUdp,
  );
  final providers = [
    ..._ruleProviderLines(routing, listPaths),
    ...?parts?.providers,
    ...geosite.providerLines(),
  ];
  final listLines = [if (providers.isNotEmpty) 'rule-providers:', ...providers];
  final hasProcessRules =
      (routing?.rules.any((r) => r.type == 'process-name' && r.isValid) ??
          false) ||
      (clashPlan?.rules.any((r) => r.needsProcess) ?? false);
  final hasGeoIpRules =
      (routing?.rules.any((r) => r.type == 'geoip' && r.isValid) ?? false) ||
      (clashPlan?.rules.any((r) => r.types.contains('GEOIP')) ?? false);
  final lines = <String>[
    if (parts == null && isProbeUrl(probeUrl))
      'anoya-probe: {url: ${jsonEncode(probeUrl)}, '
          'timeout-ms: ${probeTimeout.inMilliseconds}}',
    collectLogs ? 'log-level: debug' : 'log-level: silent',
    'mode: rule',
    'profile:',
    '  store-fake-ip: true',
    'ipv6: true',
    hasProcessRules ? 'find-process-mode: strict' : 'find-process-mode: "off"',
    // Empty URLs stop mihomo downloading a missing database mid-startTunnel.
    'geox-url:',
    "  geoip: ''",
    "  geosite: ''",
    "  mmdb: ''",
    "  asn: ''",
    if (hasGeoIpRules) ...['geodata-mode: false', 'geo-auto-update: false'],
    'dns:',
    '  enable: true',
    '  enhanced-mode: fake-ip',
    '  fake-ip-range: $kFakeIpRange',
    '  fake-ip-range6: $kFakeIpRange6',
    if (plan.needsBootstrapNameserver) ...[
      '  default-nameserver:',
      '    - 1.1.1.1',
    ],
    '  proxy-server-nameserver:',
    for (final ns in plan.bootstrap) '    - ${yamlScalar(ns)}',
    '  nameserver:',
    for (final r in plan.resolvers) '    - ${yamlScalar(r.wire)}',
    if (localDns.isNotEmpty) ...[
      '  direct-nameserver:',
      '    - ${yamlScalar(localDns)}',
      '  direct-nameserver-follow-policy: true',
    ],
    if (dnsPolicy.isNotEmpty) ...[
      '  nameserver-policy:',
      for (final e in dnsPolicy.entries)
        '    ${yamlScalar(e.key)}: ${yamlScalar(e.value)}',
      '  fake-ip-filter:',
      for (final d in dnsPolicy.keys) '    - ${yamlScalar(d)}',
    ],
    'sniffer:',
    '  enable: true',
    '  force-dns-mapping: true',
    '  parse-pure-ip: true',
    '  override-destination: false',
    '  sniff:',
    '    HTTP:',
    '      ports: [80, 8080-8880]',
    '    TLS:',
    '      ports: [443, 8443]',
    '    QUIC:',
    '      ports: [443, 8443]',
    'tun:',
    '  enable: true',
    if (device != null) '  device: ${yamlScalar(device)}',
    if (device != null) '  stack: mixed' else '  stack: gvisor',
    '  disable-icmp-forwarding: true',
    '  dns-hijack:',
    '    - any:53',
    '  inet6-address:',
    '    - $kTunInet6Address',
    '  auto-route: ${device != null}',
    // Windows Smart Multi-Homed Name Resolution also queries the ISP resolver.
    if (device != null && strictRoute) '  strict-route: true',
    // Android bans netlink since 11; VpnService.protect() avoids loops instead.
    '  auto-detect-interface: $autoDetectInterface',
    '  mtu: $mtu',
    'proxies:',
    ...proxyLines,
    'proxy-groups:',
    ...groupLines,
    '  - name: $kTunnelOutbound',
    '    type: select',
    '    proxies: [$entry]',
    ...listLines,
    if (listRevision != null)
      '# rule-list-content: ${jsonEncode(listRevision)}',
    'rules:',
    // Refusing the decoy makes Android's Private DNS probe fall back to plain DNS.
    if (dnsDecoy != null) '  - IP-CIDR,$dnsDecoy/32,REJECT,no-resolve',
    ...ruleLines,
    if (parts != null)
      ...parts.rules
    else if (routing?.mode == 'split')
      '  - MATCH,DIRECT'
    else ...[
      '  - MATCH,PROXY',
      if (!shape.carriesUdp) '  - MATCH,REJECT',
    ],
  ];
  return '${lines.join('\n')}\n';
}

({Set<String> outbounds, bool carriesUdp}) engineShape(
  Location location, {
  ProxyGroup? group,
  List<Location> members = const [],
}) {
  final shapeless = group == null
      ? location.isPlaceholder
      : members.isEmpty || members.any((m) => m.isPlaceholder);
  if (shapeless) {
    return (outbounds: <String>{'DIRECT', 'REJECT'}, carriesUdp: false);
  }
  final rendered = group == null
      ? [_mihomoProxy(location)]
      : [for (final m in members) _mihomoProxy(m)];
  return (
    outbounds: <String>{
      kTunnelOutbound,
      'DIRECT',
      'REJECT',
      if (group == null)
        'proxy'
      else ...[
        kGroupName,
        for (var i = 0; i < members.length; i++) 'p$i',
      ],
    },
    carriesUdp: rendered.isNotEmpty && rendered.every((p) => p['udp'] == true),
  );
}

Map<String, String> _groupAliases(ClashPlan? plan) => {
  if (plan != null)
    for (final (i, g) in plan.groups.indexed) g.name: planGroupName(i),
};

DnsPlan subscriptionDnsPlan(
  ClashPlan plan,
  List<Location> locations,
  List<String> dns,
  String fallback,
) {
  final parts = _planParts(
    plan,
    locations,
    const {},
    const {},
    _Geosite(const {}),
    lanDirect: false,
  );
  return dnsPlanFor(
    dns: dns,
    fallback: fallback,
    outbounds: parts.outbounds,
    carriesUdp: parts.carriesUdp,
    aliases: _groupAliases(plan),
  );
}

const kGroupName = 'group';

const kTunnelOutbound = 'PROXY';

bool isProbeUrl(String url) {
  if (url.isEmpty || url.contains(RegExp(r'[\x00-\x20\x7f]'))) return false;
  final uri = Uri.tryParse(url);
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

const kMinGroupInterval = Duration(minutes: 5);

typedef _PlanParts = ({
  List<String> proxies,
  List<String> groups,
  List<String> providers,
  List<String> rules,
  List<String> privateRoutes,
  List<String> directNames,
  String entry,
  Set<String> outbounds,
  bool carriesUdp,
});

String planProxyName(int locationIndex) => 'p$locationIndex';

String planGroupName(int groupIndex) => 'g$groupIndex';

_PlanParts _planParts(
  ClashPlan plan,
  List<Location> locations,
  Map<String, String> choices,
  Map<String, String> listPaths,
  _Geosite geosite, {
  required bool lanDirect,
}) {
  final locIndex = {for (final (i, l) in locations.indexed) l.id: i};
  final groupIndex = {for (final (i, g) in plan.groups.indexed) g.name: i};
  final rendered = <int, Map<String, dynamic>>{};
  void use(String ref) {
    final i = locIndex[ref];
    if (i == null || rendered.containsKey(i)) return;
    try {
      rendered[i] = {..._mihomoProxy(locations[i]), 'name': planProxyName(i)}
        ..remove('dialer-proxy');
    } on StateError catch (e) {
      Log.e('subscription rules: server left out', '${locations[i].label}: $e');
    }
  }

  for (final g in plan.groups) {
    g.members.forEach(use);
  }
  for (final r in plan.rules) {
    use(r.target);
  }
  for (final via in plan.dialers.values) {
    use(via);
  }

  String? nameOf(String ref) {
    if (ref == ClashPlan.direct) return 'DIRECT';
    if (ref == ClashPlan.block) return 'REJECT';
    final group = ClashPlan.groupNameOf(ref);
    if (group != null) {
      final i = groupIndex[group];
      return i == null ? null : planGroupName(i);
    }
    final i = locIndex[ref];
    return i == null || !rendered.containsKey(i) ? null : planProxyName(i);
  }

  final proxies = <String>[];
  for (final MapEntry(key: i, value: proxy) in rendered.entries) {
    final via = nameOf(plan.dialers[locations[i].id] ?? '');
    proxies.addAll(_emitProxy({...proxy, 'dialer-proxy': ?via}));
  }

  final groups = <String>[];
  for (final (i, g) in plan.groups.indexed) {
    final chosen = g.isSelect ? effectiveMember(g, choices) : null;
    final ordered = [?chosen, ...g.members.where((m) => m != chosen)];
    final names = [for (final m in ordered) ?nameOf(m)];
    final members = names.isEmpty ? const ['REJECT'] : names;
    final name = planGroupName(i);
    if (g.isSelect) {
      groups.addAll([
        '  - name: $name',
        '    type: select',
        '    proxies: [${members.join(', ')}]',
      ]);
    } else {
      groups.addAll(_emitGroup(g.engineGroup, name, members));
    }
  }

  final providers = <String>[];
  final listNames = <String, String>{};
  for (final (i, l) in plan.lists.indexed) {
    final path = listPaths[l.name];
    if (path == null) continue;
    listNames[l.name] = 'l$i';
    providers.addAll([
      '  l$i:',
      '    type: file',
      '    path: ${yamlScalar(path)}',
      '    behavior: ${l.behavior}',
      '    format: ${l.format}',
    ]);
  }
  for (final (i, l) in plan.inline.indexed) {
    listNames[l.name] = 'i$i';
    providers.addAll([
      '  i$i:',
      '    type: inline',
      '    behavior: ${l.behavior}',
      '    payload:',
      for (final e in l.payload) '      - ${yamlScalar(e)}',
    ]);
  }

  final behaviors = {
    for (final l in plan.lists) l.name: l.behavior,
    for (final l in plan.inline) l.name: l.behavior,
  };
  final rules = <String>[];
  final privateRoutes = <String>[];
  final directNames = <String>[];
  final carriesUdp =
      rendered.isNotEmpty && rendered.values.every((p) => p['udp'] == true);
  var catchAll = false;
  for (final r in plan.rules) {
    final target = nameOf(r.target);
    if (target == null ||
        !r.lists.every(listNames.containsKey) ||
        !r.geosites.every(geosite.has)) {
      continue;
    }
    final head = switch (r.type) {
      'RULE-SET' => 'RULE-SET,${listNames[r.payload]!}',
      'GEOSITE' => geosite.condition(r.payload)!,
      _ => '${r.type},${_nestedPayload(r.payload, listNames, geosite)}',
    };
    final line = r.isCatchAll
        ? 'MATCH,$target'
        : [head, target, ...r.options].join(',');
    final lines = lanDirect && r.type == 'IP-CIDR' && withinLan(r.payload)
        ? privateRoutes
        : rules;
    lines.add('  - ${yamlScalar(line)}');
    // mihomo skips matching rules whose selected outbound cannot carry UDP.
    if (!carriesUdp && target != 'DIRECT' && target != 'REJECT') {
      final reject = r.isCatchAll
          ? 'MATCH,REJECT'
          : [head, 'REJECT', ...r.options].join(',');
      lines.add('  - ${yamlScalar(reject)}');
    }
    if (nameOf(resolvePlanRef(r.target, plan, choices)) == 'DIRECT') {
      directNames.addAll(switch (r.type) {
        'DOMAIN-SUFFIX'
            when RoutingRule.isValidValue('domain-suffix', r.payload) =>
          ['+.${r.payload}'],
        'DOMAIN' when RoutingRule.isValidValue('domain-exact', r.payload) => [
          r.payload,
        ],
        'GEOSITE' => geosite.dnsNames(r.payload),
        'RULE-SET' when behaviors[r.payload] != 'ipcidr' => [
          'rule-set:${listNames[r.payload]}',
        ],
        _ => const <String>[],
      });
    }
    if (r.isCatchAll) {
      catchAll = true;
      break;
    }
  }
  if (!catchAll) rules.add('  - MATCH,DIRECT');

  final main = nameOf(resolvePlanRef(plan.catchAll, plan, choices));
  final entry = main != null && main != 'DIRECT' && main != 'REJECT'
      ? main
      : plan.groups.isNotEmpty
      ? planGroupName(0)
      : rendered.isNotEmpty
      ? planProxyName(rendered.keys.first)
      : 'DIRECT';
  return (
    proxies: proxies,
    groups: groups,
    providers: providers,
    rules: rules,
    privateRoutes: privateRoutes,
    directNames: directNames,
    entry: entry,
    outbounds: {
      kTunnelOutbound,
      'DIRECT',
      'REJECT',
      for (final i in rendered.keys) planProxyName(i),
      for (var i = 0; i < plan.groups.length; i++) planGroupName(i),
    },
    carriesUdp: carriesUdp,
  );
}

String _nestedPayload(
  String payload,
  Map<String, String> listNames,
  _Geosite geosite,
) => payload
    .replaceAllMapped(
      nestedListPattern,
      (m) => m[0]!.replaceFirst(m[1]!, listNames[m[1]!.trim()]!),
    )
    .replaceAllMapped(
      nestedGeositePattern,
      (m) => '(${geosite.condition(m[1]!)!}',
    );

List<String> _emitGroup(ProxyGroup group, String name, List<String> members) {
  if (!ProxyGroup.types.contains(group.type)) {
    throw StateError('Unsupported proxy group type');
  }
  final out = <String>['  - name: $name', '    type: ${group.type}'];
  if (group.type == 'load-balance' && group.strategy.isNotEmpty) {
    out.add('    strategy: ${group.strategy}');
  }

  final url = Uri.tryParse(group.testUrl);
  final safe = url != null && url.scheme == 'https' && url.host.isNotEmpty
      ? group.testUrl
      : kDefaultGroupTestUrl;
  out.add('    url: ${yamlScalar(safe)}');
  final asked = Duration(seconds: group.intervalSeconds);
  final interval = asked < kMinGroupInterval ? kMinGroupInterval : asked;
  out.add('    interval: ${interval.inSeconds}');
  if (group.type == 'url-test' && group.tolerance > 0) {
    out.add('    tolerance: ${group.tolerance}');
  }
  out.add('    proxies: [${members.join(', ')}]');
  return out;
}

const kDefaultGroupTestUrl = 'https://cp.cloudflare.com/generate_204';

const kFakeIpRange = '198.18.0.1/16';
const kFakeIpRange6 = 'fc00::/18';

const kTunInet6Address = 'fdfe:dcba:9876::1/126';

const kTunMtu = 1500;

const kAndroidTunMtu = 9000;

const kAndroidDnsDecoy = '172.19.0.2';

const kSupportedProxyTypes = {
  'vless',
  'vmess',
  'trojan',
  'ss',
  'hysteria2',
  'tuic',
  'wireguard',
};

const kSubscriptionProxyTypes = {
  'vless',
  'vmess',
  'trojan',
  'ss',
  'hysteria2',
  'tuic',
  'wireguard',
};

Map<String, dynamic> _mihomoProxy(Location location) {
  final type = location.proxyType;
  if (location.isPlaceholder) {
    throw StateError(
      'this server has no settings yet — it must be issued '
      'before it can be rendered (ADR-009)',
    );
  }
  if (!kSupportedProxyTypes.contains(type)) {
    throw StateError('unsupported proxy type: $type');
  }
  final p = location.proxy;
  if (p['reality'] is Map && p['reality-opts'] == null) {
    final r = Map<String, dynamic>.from(p['reality'] as Map);
    final m = <String, dynamic>{
      'name': 'proxy',
      'type': 'vless',
      'server': p['server'],
      'port': p['port'],
      'uuid': p['uuid'],
      'network': 'tcp',
      'udp': true,
      'tls': p['tls'] ?? true,
    };
    if ((p['flow'] as String?)?.isNotEmpty ?? false) m['flow'] = p['flow'];
    m['servername'] = r['server_name'];
    m['client-fingerprint'] = 'chrome';
    m['reality-opts'] = {
      'public-key': r['public_key'],
      'short-id': r['short_id'],
    };
    return m;
  }
  final m = <String, dynamic>{'name': 'proxy'};
  for (final e in p.entries) {
    if (e.key != 'name') m[e.key] = e.value;
  }
  // Of the engine's browser hellos only Chrome's carries the X25519MLKEM768 share such a server demands.
  final reality = m['reality-opts'];
  if (reality is Map &&
      reality['support-x25519mlkem768'] == true &&
      m['client-fingerprint'] != 'chrome') {
    m['client-fingerprint'] = 'chrome';
  }
  return m;
}

List<Map<String, dynamic>> _dialersOf(
  List<Map<String, dynamic>> proxies,
  List<Location> locations,
) {
  final byName = {
    for (final l in locations)
      if (l.proxy['name'] != null) '${l.proxy['name']}': l,
  };
  final names = <String, String>{};
  final dialers = <Map<String, dynamic>>[];

  void link(Map<String, dynamic> proxy, Set<String> chain) {
    final via = proxy['dialer-proxy']?.toString();
    if (via == null) return;
    if (chain.contains(via)) throw StateError('the proxy chain loops');
    var name = names[via];
    if (name == null) {
      final location = byName[via];
      if (location == null) {
        throw StateError(
          'chained through an outbound that is not a server of this '
          'configuration',
        );
      }
      name = names[via] = 'd${names.length}';
      final dialer = {..._mihomoProxy(location), 'name': name};
      link(dialer, {...chain, via});
      dialers.add(dialer);
    }
    proxy['dialer-proxy'] = name;
  }

  for (final p in proxies) {
    link(p, {});
  }
  return dialers;
}

List<String> _emitProxy(Map<String, dynamic> proxy) {
  final body = _mapLines(proxy, 4);
  body[0] = '  - ${body[0].substring(4)}';
  return body;
}

List<String> _mapLines(Map<String, dynamic> m, int indent) {
  final pad = ' ' * indent;
  final out = <String>[];
  m.forEach((k, v) {
    if (v == null) return;
    final key = yamlKey(k);
    if (v is Map) {
      out.add('$pad$key:');
      out.addAll(_mapLines(v.cast<String, dynamic>(), indent + 2));
    } else if (v is List) {
      out.add('$pad$key:');
      for (final e in v) {
        if (e != null) out.add('${' ' * (indent + 2)}- ${yamlScalar(e)}');
      }
    } else {
      out.add('$pad$key: ${yamlScalar(v)}');
    }
  });
  return out;
}

const _ruleTypeMap = {
  'domain-suffix': 'DOMAIN-SUFFIX',
  'domain-keyword': 'DOMAIN-KEYWORD',
  'domain-exact': 'DOMAIN',
  'domain-regex': 'DOMAIN-REGEX',
  'ip-cidr': 'IP-CIDR',
  'process-name': 'PROCESS-NAME',
  'geoip': 'GEOIP',
  'geosite': 'GEOSITE',
  'rule-list': 'RULE-SET',
};

const _actionMap = {'proxy': 'PROXY', 'direct': 'DIRECT', 'block': 'REJECT'};

const _inlineBehavior = {
  'domain-suffix': 'domain',
  'domain-exact': 'domain',
  'ip-cidr': 'ipcidr',
};

bool _inlined(RoutingRule r) =>
    r.values.length > 1 && _inlineBehavior.containsKey(r.type);

String _inlineName(int index) => '_inline_$index';

List<String> _ruleProviderLines(Routing? routing, Map<String, String> paths) {
  if (routing == null) return const [];
  final used = routing.rules
      .where((r) => r.needsRuleList && r.isValid && paths.containsKey(r.value))
      .map((r) => r.value)
      .toSet();
  final out = <String>[];
  for (final name in used) {
    final list = routing.listNamed(name);
    if (list == null || !list.isValid) continue;
    out.addAll([
      '  ${yamlKey(name)}:',
      '    type: file',
      '    path: ${yamlScalar(paths[name])}',
      '    behavior: ${list.behavior}',
      '    format: ${list.format}',
    ]);
  }
  for (final (i, r) in routing.rules.indexed) {
    if (!_inlined(r) || !r.isValid || _actionMap[r.action] == null) continue;
    out.addAll([
      '  ${_inlineName(i)}:',
      '    type: inline',
      '    behavior: ${_inlineBehavior[r.type]}',
      '    payload:',
      for (final v in r.values)
        '      - ${yamlScalar(r.type == 'domain-suffix' ? '+.$v' : v)}',
    ]);
  }
  return out;
}

List<String> _directNames(
  Routing? routing,
  Map<String, String> paths,
  _Geosite geosite,
) => [
  if (routing != null)
    for (final (i, r) in routing.rules.indexed)
      if (r.action == 'direct' && r.isValid)
        ...switch (r.type) {
          _ when _inlined(r) =>
            _inlineBehavior[r.type] == 'domain'
                ? ['rule-set:${_inlineName(i)}']
                : const <String>[],
          'domain-suffix' => [for (final v in r.values) '+.$v'],
          'domain-exact' => r.values,
          'geosite' => [for (final v in r.values) ...geosite.dnsNames(v)],
          'rule-list' => [
            for (final v in r.values)
              if (paths.containsKey(v) &&
                  (routing.listNamed(v)?.isValid ?? false) &&
                  routing.listNamed(v)!.behavior != 'ipcidr')
                'rule-set:$v',
          ],
          _ => const <String>[],
        },
];

List<String> _routingRuleLines(
  Routing? routing,
  Map<String, String> paths,
  bool processNamesNeedExe,
  _Geosite geosite, {
  required bool guardUdp,
  required List<String> privateRoutes,
}) {
  if (routing == null) return privateRoutes;
  final out = <String>[];
  for (final (i, r) in routing.rules.indexed) {
    if (privateRoutes.isNotEmpty && kLanDirectRules.contains(r)) {
      out.addAll(privateRoutes);
      privateRoutes = const [];
    }
    final type = _ruleTypeMap[r.type];
    final action = _actionMap[r.action];
    if (r.needsRuleList && !paths.containsKey(r.value)) {
      Log.e('routing: skipping rule-list rule', 'no local copy of ${r.value}');
      continue;
    }
    if (type == null || action == null || !r.isValid) {
      Log.e(
        'routing: skipping invalid rule',
        '${r.type},${r.values.join(' ')},${r.action}',
      );
      continue;
    }
    final suffix =
        r.noResolve && const {'ip-cidr', 'geoip', 'rule-list'}.contains(r.type)
        ? ',no-resolve'
        : '';
    void emit(String condition) {
      void add(String target) {
        final line = '$condition,$target$suffix';
        out.add('  - ${r.type == 'geosite' ? yamlScalar(line) : line}');
      }

      add(action);
      if (guardUdp && action == 'PROXY') add('REJECT');
    }

    if (_inlined(r)) {
      emit('RULE-SET,${_inlineName(i)}');
      continue;
    }
    for (final v in r.values) {
      if (r.type == 'geosite') {
        final condition = geosite.condition(v);
        if (condition == null) {
          Log.e('routing: skipping geosite rule', 'no compiled list for $v');
        } else {
          emit(condition);
        }
        continue;
      }
      final value = r.type == 'geoip' ? v.toUpperCase() : v;
      emit('$type,$value');
      if (r.type == 'process-name' &&
          processNamesNeedExe &&
          !v.toLowerCase().endsWith('.exe')) {
        emit('$type,$value.exe');
      }
    }
  }
  return [...out, ...privateRoutes];
}

class _Geosite {
  _Geosite(this._files)
    : _index = {
        for (final (i, name) in (_files.keys.toList()..sort()).indexed) name: i,
      };

  final Map<String, GeositeFiles> _files;
  final Map<String, int> _index;
  final _used = <String>{};

  bool has(String value) => _files.containsKey(GeositeLists.baseName(value));

  bool _negated(String value) => value.trim().startsWith('!');

  List<String> _providers(String base) {
    final f = _files[base]!;
    final i = _index[base]!;
    _used.add(base);
    return [if (f.domains != null) 'gs$i', if (f.classical != null) 'gs${i}k'];
  }

  String? condition(String value) {
    if (!has(value)) return null;
    final refs = [
      for (final p in _providers(GeositeLists.baseName(value))) 'RULE-SET,$p',
    ];
    final any = refs.length == 1 ? refs.single : 'OR,((${refs.join('),(')}))';
    return _negated(value) ? 'NOT,(($any))' : any;
  }

  List<String> dnsNames(String value) => !has(value) || _negated(value)
      ? const []
      : [
          for (final p in _providers(GeositeLists.baseName(value)))
            'rule-set:$p',
        ];

  List<String> providerLines() {
    final out = <String>[];
    for (final base
        in _used.toList()..sort((a, b) => _index[a]!.compareTo(_index[b]!))) {
      final f = _files[base]!;
      final i = _index[base]!;
      for (final (name, path, behavior) in [
        if (f.domains != null) ('gs$i', f.domains!, 'domain'),
        if (f.classical != null) ('gs${i}k', f.classical!, 'classical'),
      ]) {
        out.addAll([
          '  $name:',
          '    type: file',
          '    path: ${yamlScalar(path)}',
          '    behavior: $behavior',
          '    format: text',
        ]);
      }
    }
    return out;
  }
}
