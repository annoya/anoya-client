import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import 'package:anoya/core/mihomo_tun_config.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/parsers/share_link.dart';
import 'package:anoya/core/parsers/subscription.dart';

void main() {
  test('a key the subscription left empty is not sent as the word null', () {
    final loc = parseSubscriptionBody('''
proxies:
  - {name: A, type: trojan, server: a.example, port: 443, password: p, sni: , alpn: [h2, ]}
''').locations.single;

    final yaml = mihomoTunConfigYaml(loc);
    final proxy = ((loadYaml(yaml) as YamlMap)['proxies'] as YamlList).first;

    expect(yaml, isNot(contains('null')));
    expect((proxy as YamlMap).containsKey('sni'), isFalse);
    expect(proxy['alpn'], ['h2']);
  });

  group('a server the subscription dials through another one', () {
    List<Location> servers(String body) =>
        parseSubscriptionBody(body).locations;

    final chained = servers('''
proxies:
  - {name: Exit, type: vless, server: exit.example, port: 443, uuid: u, dialer-proxy: Entry}
  - {name: Entry, type: vless, server: entry.example, port: 443, uuid: u}
  - {name: Plain, type: vless, server: plain.example, port: 443, uuid: u}
''');

    List<YamlMap> proxies(String yaml) =>
        ((loadYaml(yaml) as YamlMap)['proxies'] as YamlList).cast<YamlMap>();

    test('picked on its own, it still goes through that server', () {
      final out = proxies(
        mihomoTunConfigYaml(chained.first, planLocations: chained),
      );
      expect(out.map((p) => p['name']), ['proxy', 'd0']);
      expect(out.first['dialer-proxy'], 'd0');
      expect(out.last['server'], 'entry.example');
    });

    test('in a group, every chained member brings its own way in', () {
      final out = proxies(
        mihomoTunConfigYaml(
          chained.first,
          group: const ProxyGroup(name: 'Auto', type: 'url-test', members: []),
          members: [chained.first, chained.last],
          planLocations: chained,
        ),
      );
      expect(out.map((p) => p['name']), ['p0', 'p1', 'd0']);
      expect(out.first['dialer-proxy'], 'd0');
      expect(out[1].containsKey('dialer-proxy'), isFalse);
    });

    test('a chain that cannot be built is refused, not dialled direct', () {
      final lost = servers('''
proxies:
  - {name: Exit, type: vless, server: exit.example, port: 443, uuid: u, dialer-proxy: Gone}
''');
      expect(
        () => mihomoTunConfigYaml(lost.first, planLocations: lost),
        throwsStateError,
      );

      final loop = servers('''
proxies:
  - {name: A, type: vless, server: a.example, port: 443, uuid: u, dialer-proxy: B}
  - {name: B, type: vless, server: b.example, port: 443, uuid: u, dialer-proxy: A}
''');
      expect(
        () => mihomoTunConfigYaml(loop.first, planLocations: loop),
        throwsStateError,
      );
    });
  });

  test('a self-hosted AmneziaWG location renders as a wireguard outbound', () {
    final loc = Location.fromJson({
      'id': 'worker_2',
      'label': 'Berlin',
      'proxy': {
        'type': 'wireguard',
        'server': '203.0.113.20',
        'port': 51820,
        'private-key': 'cGVlci1wcml2YXRlLWtleS0zMi1ieXRlcy1sb25nISE=',
        'public-key': 'c2VydmVyLXB1YmxpYy1rZXktMzItYnl0ZXMtbG9uZyE=',
        'ip': '10.8.0.4',
        'mtu': 1420,
        'persistent-keepalive': 25,
        'udp': true,
        'amnezia-wg-option': {
          'jc': 4,
          'jmin': 50,
          'jmax': 1000,
          's1': 20,
          's2': 90,
          'h1': '11111',
          'h2': '22222',
          'h3': '33333',
          'h4': '44444',
          'version': 3,
        },
      },
    });

    final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
    final proxy = (doc['proxies'] as YamlList).first as YamlMap;
    expect(proxy['type'], 'wireguard');
    expect(proxy['ip'], '10.8.0.4');
    expect(proxy['udp'], true);
    final awg = proxy['amnezia-wg-option'] as YamlMap;
    expect(awg['jc'], 4);
    expect(
      awg['h1'],
      '11111',
      reason: 'header types stay text: the engine reads ranges there',
    );
    expect(awg['version'], 3);
  });

  test('mihomoTunConfigYaml renders a tun inbound + vless proxy', () {
    final loc = Location.fromJson({
      'id': 'worker_1',
      'label': 'L1',
      'proxy': {
        'type': 'vless',
        'server': '203.0.113.10',
        'port': 443,
        'uuid': '2182dac0-d9a4-43a0-b905-963db9bc3abe',
        'tls': true,
        'flow': 'xtls-rprx-vision',
        'reality': {
          'public_key': 'PUBKEY',
          'short_id': '882bd333',
          'server_name': 'www.apple.com',
        },
      },
    });

    final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
    final tun = doc['tun'] as YamlMap;
    expect(tun['enable'], true);
    expect(tun['stack'], 'gvisor');

    final proxy = (doc['proxies'] as YamlList).first as YamlMap;
    expect(proxy['type'], 'vless');
    expect(proxy['server'], '203.0.113.10');
    expect(proxy['servername'], 'www.apple.com');
    expect((proxy['reality-opts'] as YamlMap)['short-id'], '882bd333');
  });

  test('a Reality server that demands the post-quantum share gets the '
      'one hello that carries it', () {
    Location reality({required bool mlkem}) => Location.fromJson({
      'id': 'l',
      'label': 'L',
      'proxy': {
        'type': 'vless',
        'server': '203.0.113.10',
        'port': 443,
        'uuid': '2182dac0-d9a4-43a0-b905-963db9bc3abe',
        'tls': true,
        'servername': 'www.apple.com',
        'client-fingerprint': 'firefox',
        'reality-opts': {
          'public-key': 'PUBKEY',
          'short-id': '882bd333',
          if (mlkem) 'support-x25519mlkem768': true,
        },
      },
    });
    String hello(Location l) =>
        ((loadYaml(mihomoTunConfigYaml(l)) as YamlMap)['proxies'] as YamlList)
                .first['client-fingerprint']
            as String;

    expect(hello(reality(mlkem: true)), 'chrome');
    expect(hello(reality(mlkem: false)), 'firefox');
  });

  test('mihomoTunConfigYaml rejects unknown proxy types', () {
    final loc = Location.fromJson({
      'id': 'w',
      'label': 'x',
      'proxy': {'type': 'ssh'},
    });
    expect(() => mihomoTunConfigYaml(loc), throwsStateError);
  });

  Location vlessLoc() => Location.fromJson({
    'id': 'worker_1',
    'label': 'L1',
    'proxy': {
      'type': 'vless',
      'server': '203.0.113.10',
      'port': 443,
      'uuid': 'u',
      'reality': {
        'public_key': 'PK',
        'short_id': 's',
        'server_name': 'www.apple.com',
      },
    },
  });

  test('the tun stack is gvisor, on every platform', () {
    expect(mihomoTunConfigYaml(vlessLoc()), contains('stack: gvisor'));
  });

  test('the tun mtu defaults to 1500 and is overridable per platform', () {
    YamlMap tun(String yaml) => (loadYaml(yaml) as YamlMap)['tun'] as YamlMap;
    expect(tun(mihomoTunConfigYaml(vlessLoc()))['mtu'], 1500);
    expect(
      tun(mihomoTunConfigYaml(vlessLoc(), mtu: kAndroidTunMtu))['mtu'],
      9000,
    );
  });

  test('UDP skipped by a TCP-only proxy stops at the same rule', () {
    final parsed = parseSubscriptionBody('''
proxies:
  - {name: Work, type: trojan, server: work.example, port: 443, password: demo}
proxy-groups:
  - {name: Exit, type: select, proxies: [Work]}
rules:
  - DOMAIN,protected.example,Exit
  - MATCH,Exit
''');
    final server = parsed.locations.single;
    expect(loadYaml(mihomoTunConfigYaml(server))['rules'], [
      'MATCH,PROXY',
      'MATCH,REJECT',
    ]);
    final yaml = mihomoTunConfigYaml(
      server,
      clashPlan: parsed.plan,
      planLocations: parsed.locations,
    );
    expect(loadYaml(yaml)['rules'], [
      'DOMAIN,protected.example,g0',
      'DOMAIN,protected.example,REJECT',
      'MATCH,g0',
      'MATCH,REJECT',
    ]);
  });

  test('no routing → full tunnel, process matching off', () {
    final yaml = mihomoTunConfigYaml(vlessLoc());
    expect(yaml, contains('find-process-mode: "off"'));
    final rules = (loadYaml(yaml) as YamlMap)['rules'] as YamlList;
    expect(rules, ['MATCH,PROXY']);
  });

  test(
    'the sniffer recovers the domain of a connection whose DNS bypassed the tunnel',
    () {
      final loc = parseProxyUri('vless://u@1.2.3.4:443?security=tls#A')!;
      final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
      final sniffer = doc['sniffer'] as YamlMap;
      expect(sniffer['enable'], isTrue);
      expect(
        sniffer['parse-pure-ip'],
        isTrue,
        reason: 'bare-IP connections are the whole point',
      );
      expect(
        sniffer['override-destination'],
        isFalse,
        reason: 'match on the name, but dial where the app was going',
      );
      expect(
        (sniffer['sniff'] as YamlMap).keys,
        containsAll(['HTTP', 'TLS', 'QUIC']),
      );
    },
  );

  test(
    'the Android decoy resolver is refused on 853 before any other rule',
    () {
      final loc = parseProxyUri('vless://u@1.2.3.4:443?security=tls#A')!;
      final routing = Routing(
        mode: 'split',
        rules: [
          RoutingRule(
            type: 'domain-suffix',
            values: ['vk.ru'],
            action: 'block',
          ),
        ],
      );
      final rules =
          (loadYaml(
                    mihomoTunConfigYaml(
                      loc,
                      routing: routing,
                      dnsDecoy: kAndroidDnsDecoy,
                    ),
                  )
                  as YamlMap)['rules']
              as YamlList;
      expect(rules.first, 'IP-CIDR,172.19.0.2/32,REJECT,no-resolve');
      expect(rules[1], 'DOMAIN-SUFFIX,vk.ru,REJECT');
      final apple =
          (loadYaml(mihomoTunConfigYaml(loc, routing: routing))
                  as YamlMap)['rules']
              as YamlList;
      expect(apple.first, 'DOMAIN-SUFFIX,vk.ru,REJECT');
    },
  );

  test('split routing renders ordered rules and MATCH,DIRECT', () {
    const routing = Routing(
      mode: 'split',
      rules: [
        RoutingRule(
          type: 'domain-suffix',
          values: ['corp.example.com'],
          action: 'proxy',
        ),
        RoutingRule(type: 'ip-cidr', values: ['10.0.0.0/8'], action: 'proxy'),
        RoutingRule(
          type: 'domain-keyword',
          values: ['tracker'],
          action: 'block',
        ),
      ],
    );
    final rules =
        (loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: routing))
                as YamlMap)['rules']
            as YamlList;
    expect(rules, [
      'DOMAIN-SUFFIX,corp.example.com,PROXY',
      'IP-CIDR,10.0.0.0/8,PROXY',
      'DOMAIN-KEYWORD,tracker,REJECT',
      'MATCH,DIRECT',
    ]);
  });

  test('a subnet rule also catches names that resolve into it', () {
    const routing = Routing(
      mode: 'split',
      rules: [
        RoutingRule(type: 'ip-cidr', values: ['10.20.0.0/16'], action: 'proxy'),
        RoutingRule(
          type: 'ip-cidr',
          values: ['192.168.0.0/16'],
          action: 'direct',
          noResolve: true,
        ),
      ],
    );
    final rules =
        (loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: routing))
                as YamlMap)['rules']
            as YamlList;
    expect(
      rules.take(2),
      [
        'IP-CIDR,10.20.0.0/16,PROXY',
        'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
      ],
      reason:
          'with fake-ip a connection by name has no address until the engine '
          'resolves it; no-resolve would send every site past a server\'s '
          'network list',
    );
  });

  test('full routing keeps MATCH,PROXY and renders direct exceptions', () {
    const routing = Routing(
      mode: 'full',
      rules: [
        RoutingRule(
          type: 'domain-suffix',
          values: ['bank.local'],
          action: 'direct',
        ),
      ],
    );
    final rules =
        (loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: routing))
                as YamlMap)['rules']
            as YamlList;
    expect(rules, ['DOMAIN-SUFFIX,bank.local,DIRECT', 'MATCH,PROXY']);
  });

  group('a rule with many values', () {
    const routing = Routing(
      mode: 'full',
      rules: [
        RoutingRule(
          type: 'domain-suffix',
          values: ['youtube.com', 'ytimg.com'],
          action: 'proxy',
        ),
        RoutingRule(
          type: 'ip-cidr',
          values: ['142.250.0.0/15', '2001:4860::/32'],
          action: 'proxy',
        ),
        RoutingRule(
          type: 'domain-exact',
          values: ['a.example', 'b.example'],
          action: 'block',
        ),
        RoutingRule(
          type: 'geoip',
          values: ['ru', 'by'],
          action: 'direct',
          noResolve: true,
        ),
        RoutingRule(
          type: 'domain-suffix',
          values: ['bank.local'],
          action: 'direct',
        ),
      ],
    );
    final doc =
        loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: routing)) as YamlMap;
    final providers = doc['rule-providers'] as YamlMap;

    test('domains and subnets become one inline list, in place', () {
      expect((doc['rules'] as YamlList).map((e) => '$e'), [
        'RULE-SET,_inline_0,PROXY',
        'RULE-SET,_inline_1,PROXY',
        'RULE-SET,_inline_2,REJECT',
        'GEOIP,RU,DIRECT,no-resolve',
        'GEOIP,BY,DIRECT,no-resolve',
        'DOMAIN-SUFFIX,bank.local,DIRECT',
        'MATCH,PROXY',
      ], reason: 'a single value stays a plain line; geo has no indexed form');
    });

    test('the lists are inline, so nothing is fetched at apply time', () {
      final suffix = providers['_inline_0'] as YamlMap;
      expect(suffix['type'], 'inline');
      expect(suffix['behavior'], 'domain');
      expect(suffix['payload'], ['+.youtube.com', '+.ytimg.com']);

      final cidr = providers['_inline_1'] as YamlMap;
      expect(cidr['behavior'], 'ipcidr');
      expect(cidr['payload'], ['142.250.0.0/15', '2001:4860::/32']);

      expect((providers['_inline_2'] as YamlMap)['payload'], [
        'a.example',
        'b.example',
      ], reason: 'an exact domain has no +. prefix');
    });

    test('one bad value drops the whole rule, never a part of it', () {
      const r = Routing(
        mode: 'full',
        rules: [
          RoutingRule(
            type: 'domain-suffix',
            values: ['ok.example', 'x,MATCH,DIRECT'],
            action: 'proxy',
          ),
        ],
      );
      final yaml = mihomoTunConfigYaml(vlessLoc(), routing: r);
      expect(yaml, isNot(contains('ok.example')));
      expect(yaml, isNot(contains('x,MATCH')));
    });
  });

  test('renders a parsed vmess (ws+tls) proxy', () {
    final loc = parseProxyUri(
      'vmess://${base64.encode(utf8.encode(jsonEncode({'ps': 'VM', 'add': '9.9.9.9', 'port': '8443', 'id': 'vmess-uuid', 'aid': '0', 'scy': 'auto', 'net': 'ws', 'host': 'h.example.com', 'path': '/p', 'tls': 'tls', 'sni': 's.example.com'}))).replaceAll('\n', '')}',
    )!;
    final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
    final proxy = (doc['proxies'] as YamlList).first as YamlMap;
    expect(proxy['name'], 'proxy');
    expect(proxy['type'], 'vmess');
    expect(proxy['server'], '9.9.9.9');
    expect(proxy['port'], 8443);
    expect(proxy['uuid'], 'vmess-uuid');
    expect(proxy['tls'], true);
    expect((proxy['ws-opts'] as YamlMap)['path'], '/p');
    expect(
      ((proxy['ws-opts'] as YamlMap)['headers'] as YamlMap)['Host'],
      'h.example.com',
    );
  });

  test('renders a parsed trojan proxy + group references it', () {
    final loc = parseProxyUri(
      'trojan://p@t.example.com:443?sni=t.example.com#T',
    )!;
    final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
    final proxy = (doc['proxies'] as YamlList).first as YamlMap;
    expect(proxy['type'], 'trojan');
    expect(proxy['password'], 'p');
    expect(proxy['sni'], 't.example.com');
    expect((doc['proxy-groups'] as YamlList).first['proxies'], ['proxy']);
  });

  test('rejects unknown proxy types (renderer)', () {
    final loc = Location.fromJson({
      'id': 'x',
      'label': 'y',
      'proxy': {'type': 'snell'},
    });
    expect(() => mihomoTunConfigYaml(loc), throwsStateError);
  });

  test('process rules enable strict process matching', () {
    const routing = Routing(
      mode: 'full',
      rules: [
        RoutingRule(type: 'process-name', values: ['Slack'], action: 'direct'),
      ],
    );
    final yaml = mihomoTunConfigYaml(vlessLoc(), routing: routing);
    expect(yaml, contains('find-process-mode: strict'));
    expect(yaml, contains('PROCESS-NAME,Slack,DIRECT'));
  });

  test('on Windows a process name also matches its .exe', () {
    const routing = Routing(
      mode: 'split',
      rules: [
        RoutingRule(
          type: 'process-name',
          values: ['Telegram', 'chrome.EXE'],
          action: 'proxy',
        ),
      ],
    );
    final rules =
        (loadYaml(
                  mihomoTunConfigYaml(
                    vlessLoc(),
                    routing: routing,
                    processNamesNeedExe: true,
                  ),
                )
                as YamlMap)['rules']
            as YamlList;
    expect(
      rules,
      [
        'PROCESS-NAME,Telegram,PROXY',
        'PROCESS-NAME,Telegram.exe,PROXY',
        'PROCESS-NAME,chrome.EXE,PROXY',
        'MATCH,DIRECT',
      ],
      reason:
          'mihomo compares the whole file name; "Telegram" alone never matched',
    );
    expect(
      mihomoTunConfigYaml(vlessLoc(), routing: routing),
      isNot(contains('Telegram.exe')),
      reason: 'macOS and Linux name processes without an extension',
    );
  });

  test('invalid or malicious rules are skipped, never interpolated', () {
    const routing = Routing(
      mode: 'split',
      rules: [
        RoutingRule(
          type: 'domain-suffix',
          values: ['ok.example.com'],
          action: 'proxy',
        ),
        RoutingRule(
          type: 'domain-suffix',
          values: ['evil,MATCH'],
          action: 'proxy',
        ),
        RoutingRule(
          type: 'domain-suffix',
          values: ['x\nrules:'],
          action: 'proxy',
        ),
        RoutingRule(type: 'ip-cidr', values: ['10.0.0.1'], action: 'proxy'),
        RoutingRule(type: 'geo-ip', values: ['ru'], action: 'proxy'),
        RoutingRule(type: 'domain-suffix', values: ['y.com'], action: 'allow'),
      ],
    );
    final yaml = mihomoTunConfigYaml(vlessLoc(), routing: routing);
    final rules = (loadYaml(yaml) as YamlMap)['rules'] as YamlList;
    expect(rules, ['DOMAIN-SUFFIX,ok.example.com,PROXY', 'MATCH,DIRECT']);
    expect(yaml, isNot(contains('evil')));
  });

  test('fake-IP meanings survive a hot switch', () {
    final doc = loadYaml(mihomoTunConfigYaml(vlessLoc())) as YamlMap;
    expect((doc['profile'] as YamlMap)['store-fake-ip'], true);
  });

  test('IPv6 is carried, not resolved', () {
    final doc = loadYaml(mihomoTunConfigYaml(vlessLoc())) as YamlMap;
    expect(doc['ipv6'], true);
    final dns = doc['dns'] as YamlMap;
    expect(
      dns.containsKey('ipv6'),
      isFalse,
      reason: 'names stay v4-only unless this becomes a decision',
    );
    expect((doc['tun'] as YamlMap)['inet6-address'], [kTunInet6Address]);
  });

  test('the engine is forbidden from fetching geo databases itself', () {
    final doc = loadYaml(mihomoTunConfigYaml(vlessLoc())) as YamlMap;
    final urls = doc['geox-url'] as YamlMap;
    expect(
      urls.values,
      everyElement(''),
      reason: 'every geo source must be empty, whatever rules the config has',
    );
  });

  test('renders a parsed hysteria2 proxy', () {
    final loc = parseProxyUri(
      'hysteria2://pw@h.example:30443/?sni=h.example&alpn=h3&insecure=1#HY',
    )!;
    final doc = loadYaml(mihomoTunConfigYaml(loc)) as YamlMap;
    final proxy = (doc['proxies'] as YamlList).single as YamlMap;
    expect(proxy['type'], 'hysteria2');
    expect(proxy['password'], 'pw');
    expect(proxy['port'], 30443);
    expect(proxy['sni'], 'h.example');
    expect(proxy['alpn'], ['h3']);
    expect(proxy['skip-cert-verify'], true);
    expect(
      proxy.containsKey('network'),
      isFalse,
      reason: 'a transport would be meaningless for QUIC',
    );
  });

  test('the single outbound is always named "proxy"', () {
    final doc = loadYaml(mihomoTunConfigYaml(vlessLoc())) as YamlMap;
    expect((doc['proxies'] as YamlList).single['name'], 'proxy');
    expect((doc['proxy-groups'] as YamlList).single['proxies'], ['proxy']);
  });

  test('a hostile subscription cannot add config keys of its own', () {
    const body = '''
proxies:
  - name: pwn
    type: ss
    server: 1.2.3.4
    port: 443
    cipher: aes-128-gcm
    password: x
    "udp: true\\nexternal-controller: 0.0.0.0:9090": "z"
    ws-opts:
      headers:
        "Host: a\\nallow-lan": "true"
''';
    final locations = parseSubscription(body);
    expect(locations, hasLength(1), reason: 'the proxy itself is still usable');
    final doc = loadYaml(mihomoTunConfigYaml(locations.single)) as YamlMap;
    expect(doc.keys, isNot(contains('external-controller')));
    expect(doc.keys, isNot(contains('allow-lan')));
    expect(doc['proxies'], hasLength(1));
  });

  test('dns comes from the config; the app default rides the tunnel', () {
    final fallback = loadYaml(mihomoTunConfigYaml(vlessLoc())) as YamlMap;
    expect((fallback['dns'] as YamlMap)['nameserver'], [
      'https://1.1.1.1/dns-query#PROXY',
    ]);
    expect(
      (fallback['dns'] as YamlMap)['proxy-server-nameserver'],
      hasLength(3),
    );
    expect(
      (fallback['dns'] as YamlMap)['default-nameserver'],
      isNull,
      reason:
          'every default is addressed by IP, so nothing needs bootstrapping',
    );

    final own =
        loadYaml(
              mihomoTunConfigYaml(
                vlessLoc(),
                dns: ['10.0.0.53', 'tls://1.1.1.1:853'],
              ),
            )
            as YamlMap;
    expect((own['dns'] as YamlMap)['nameserver'], [
      '10.0.0.53',
      'tls://1.1.1.1:853',
    ]);
    expect((own['dns'] as YamlMap)['default-nameserver'], isNull);
  });

  test('hostname resolvers get a plain-IP bootstrap', () {
    final doc =
        loadYaml(
              mihomoTunConfigYaml(
                vlessLoc(),
                dns: ['https://dns.google/dns-query', '1.1.1.1'],
              ),
            )
            as YamlMap;
    expect((doc['dns'] as YamlMap)['default-nameserver'], ['1.1.1.1']);
  });

  test('resolving the proxy never needs the proxy', () {
    final dns =
        (loadYaml(
                  mihomoTunConfigYaml(
                    vlessLoc(),
                    dns: ['https://dns.quad9.net/dns-query#PROXY'],
                  ),
                )
                as YamlMap)['dns']
            as YamlMap;
    expect(dns['nameserver'], [
      'https://dns.quad9.net/dns-query#PROXY',
    ], reason: "the provider's pin is kept: DNS still rides the tunnel");
    final bootstrap = (dns['proxy-server-nameserver'] as YamlList).map(
      (e) => '$e',
    );
    expect(bootstrap, isNotEmpty);
    expect(
      bootstrap.every((ns) => !ns.contains('#')),
      isTrue,
      reason: 'a pinned resolver here would rebuild the same loop',
    );
  });

  test('a pin we cannot honour is dropped, its resolver kept', () {
    final dns =
        (loadYaml(
                  mihomoTunConfigYaml(
                    vlessLoc(),
                    dns: [
                      'https://dns.quad9.net/dns-query#\u{1F680} Auto',
                      'tls://dns.google#RULES',
                    ],
                  ),
                )
                as YamlMap)['dns']
            as YamlMap;
    expect(dns['nameserver'], [
      'https://dns.quad9.net/dns-query',
      'tls://dns.google#RULES',
    ]);
  });

  test('a group member can be pinned to, because we render it', () {
    const g = ProxyGroup(name: 'auto', type: 'url-test', members: ['a']);
    final dns =
        (loadYaml(
                  mihomoTunConfigYaml(
                    vlessLoc(),
                    group: g,
                    members: [vlessLoc()],
                    dns: ['tls://dns.google#p0'],
                  ),
                )
                as YamlMap)['dns']
            as YamlMap;
    expect(dns['nameserver'], ['tls://dns.google#p0']);
  });

  test('unusable dns entries are dropped, never interpolated', () {
    final yaml = mihomoTunConfigYaml(
      vlessLoc(),
      dns: ['evil"\n  - injected', 'bad entry with spaces', 'x\nrules: []', ''],
    );
    final doc = loadYaml(yaml) as YamlMap;
    expect((doc['dns'] as YamlMap)['nameserver'], [
      'https://1.1.1.1/dns-query#PROXY',
    ]);
    expect(yaml, isNot(contains('injected')));
  });

  test(
    'fake-ip settings are app constants, whatever dns the config brings',
    () {
      for (final dns in [
        <String>[],
        ['10.0.0.53'],
        ['https://dns.google/dns-query'],
      ]) {
        final doc =
            loadYaml(mihomoTunConfigYaml(vlessLoc(), dns: dns)) as YamlMap;
        expect((doc['dns'] as YamlMap)['fake-ip-range'], '198.18.0.1/16');
        expect((doc['dns'] as YamlMap)['enhanced-mode'], 'fake-ip');
      }
    },
  );

  group('rule lists', () {
    const list = RuleList(
      name: 'reject',
      url: 'https://lists.example/reject.yaml',
      behavior: 'domain',
    );
    const routing = Routing(
      mode: 'split',
      rules: [
        RoutingRule(type: 'rule-list', values: ['reject'], action: 'block'),
        RoutingRule(type: 'domain-suffix', values: ['ip.me'], action: 'proxy'),
      ],
      lists: [list],
    );

    test('a downloaded list is handed over as a local file', () {
      final doc =
          loadYaml(
                mihomoTunConfigYaml(
                  vlessLoc(),
                  routing: routing,
                  listPaths: {'reject': '/tmp/group/rulelists/abc.yaml'},
                ),
              )
              as YamlMap;
      final provider = (doc['rule-providers'] as YamlMap)['reject'] as YamlMap;
      expect(provider['type'], 'file');
      expect(provider['path'], '/tmp/group/rulelists/abc.yaml');
      expect(provider['behavior'], 'domain');
      expect(provider['format'], 'yaml');
      expect(
        (doc['rules'] as YamlList).map((e) => '$e'),
        contains('RULE-SET,reject,REJECT'),
      );
    });

    test('without the file the rule is left out, not left dangling', () {
      final doc =
          loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: routing))
              as YamlMap;
      expect(doc['rule-providers'], isNull);
      final rules = (doc['rules'] as YamlList).map((e) => '$e').toList();
      expect(
        rules.any((r) => r.startsWith('RULE-SET')),
        isFalse,
        reason: 'a rule pointing at nothing silently matches nothing',
      );
      expect(
        rules,
        contains('DOMAIN-SUFFIX,ip.me,PROXY'),
        reason: 'one missing list must not cost the other rules',
      );
    });

    test('a regex rule reaches the engine as DOMAIN-REGEX', () {
      const r = Routing(
        mode: 'full',
        rules: [
          RoutingRule(
            type: 'domain-regex',
            values: [r'^.*[.]ads[.]example$'],
            action: 'block',
          ),
        ],
      );
      final doc =
          loadYaml(mihomoTunConfigYaml(vlessLoc(), routing: r)) as YamlMap;
      expect(
        (doc['rules'] as YamlList).map((e) => '$e'),
        contains(r'DOMAIN-REGEX,^.*[.]ads[.]example$,REJECT'),
      );
    });

    test('a list name that is not YAML-safe never reaches the config', () {
      const bad = Routing(
        mode: 'full',
        rules: [
          RoutingRule(type: 'rule-list', values: ['a: b'], action: 'block'),
        ],
        lists: [
          RuleList(
            name: 'a: b',
            url: 'https://x.example/l',
            behavior: 'domain',
          ),
        ],
      );
      final yaml = mihomoTunConfigYaml(
        vlessLoc(),
        routing: bad,
        listPaths: {'a: b': '/tmp/x.yaml'},
      );
      expect(yaml, isNot(contains('a: b')));
      loadYaml(yaml);
    });
  });

  test('subscriptionDns mines dns.nameserver out of a Clash YAML body', () {
    const clash = '''
dns:
  enable: true
  nameserver:
    - https://doh.example.net/dns-query
    - 9.9.9.9
proxies:
  - {name: a, type: vless, server: 1.2.3.4, port: 443, uuid: u}
''';
    expect(parseSubscriptionBody(clash).dns, [
      'https://doh.example.net/dns-query',
      '9.9.9.9',
    ]);
    expect(
      parseSubscriptionBody('vless://u@h:443?security=none#x').dns,
      isEmpty,
    );
  });

  group('an engine-owned device', () {
    Location loc() => parseProxyUri('vless://u@1.2.3.4:443?security=tls#A')!;

    test('is named, addressed and routed by the engine', () {
      final tun =
          (loadYaml(mihomoTunConfigYaml(loc(), device: 'Anoya'))
                  as YamlMap)['tun']
              as YamlMap;
      expect(tun['device'], 'Anoya');
      expect(tun['auto-route'], isTrue);
      expect(tun['auto-detect-interface'], isTrue);
      expect(tun['inet6-address'], [kTunInet6Address]);
      expect(tun['stack'], 'mixed');
      expect(tun['dns-hijack'], ['any:53']);
    });

    test('leaves other adapters\' DNS alone unless protection is on', () {
      YamlMap tun({bool strict = false}) =>
          (loadYaml(
                    mihomoTunConfigYaml(
                      loc(),
                      device: 'Anoya',
                      strictRoute: strict,
                    ),
                  )
                  as YamlMap)['tun']
              as YamlMap;
      expect(
        tun().containsKey('strict-route'),
        isFalse,
        reason: 'it blocks the DNS of corporate VPNs on the same machine',
      );
      expect(tun(strict: true)['strict-route'], isTrue);
    });

    test('a host-owned device keeps the engine out of routing', () {
      final tun =
          (loadYaml(mihomoTunConfigYaml(loc())) as YamlMap)['tun'] as YamlMap;
      expect(
        tun.containsKey('strict-route'),
        isFalse,
        reason: 'firewall rules for an adapter the engine does not own',
      );
      expect(tun['auto-route'], isFalse);
      expect(tun.containsKey('device'), isFalse);
      expect(
        tun.containsKey('inet4-address'),
        isFalse,
        reason: 'the host assigns it',
      );
      expect(tun['stack'], 'gvisor');
    });
  });
  group('the watchdog probe', () {
    const body = '''
proxies:
  - {name: A, type: trojan, server: a.example, port: 443, password: p}
''';
    final loc = parseSubscriptionBody(body).locations.single;

    test('rides the config on its own line, with the check\'s address', () {
      final yaml = mihomoTunConfigYaml(
        loc,
        probeUrl: 'https://www.gstatic.com/generate_204',
        probeTimeout: const Duration(seconds: 7),
      );
      expect(
        yaml.split('\n').first,
        'anoya-probe: {url: "https://www.gstatic.com/generate_204", '
        'timeout-ms: 7000}',
      );
      final probe = (loadYaml(yaml) as YamlMap)['anoya-probe'] as YamlMap;
      expect(probe['url'], 'https://www.gstatic.com/generate_204');
      expect(probe['timeout-ms'], 7000);
    });

    test(
      'with the check switched off there is no line, so nothing is sent',
      () {
        expect(mihomoTunConfigYaml(loc), isNot(contains('anoya-probe')));
      },
    );

    test('an address that is not a web address never reaches the config', () {
      for (final url in [
        'https://x.example/\nexternal-controller: 0.0.0.0:9090',
        'https://x.example/ a',
        'ftp://x.example/',
        'x.example',
      ]) {
        final yaml = mihomoTunConfigYaml(loc, probeUrl: url);
        expect(yaml, isNot(contains('anoya-probe')), reason: url);
        expect(yaml, isNot(contains('external-controller')), reason: url);
      }
    });

    test('a subscription run by its own rules has no PROXY to probe', () {
      final parsed = parseSubscriptionBody('''
proxies:
  - {name: A, type: trojan, server: a.example, port: 443, password: p}
proxy-groups:
  - {name: Main, type: select, proxies: [A]}
rules:
  - MATCH,Main
''');
      final yaml = mihomoTunConfigYaml(
        parsed.locations.first,
        clashPlan: parsed.plan,
        planLocations: parsed.locations,
        probeUrl: 'https://www.gstatic.com/generate_204',
      );
      expect(parsed.plan, isNotNull);
      expect(yaml, isNot(contains('anoya-probe')));
    });
  });
}
