import 'package:flutter_test/flutter_test.dart';
import 'package:anoya/core/geosite_lists.dart';
import 'package:anoya/core/mihomo_tun_config.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/parsers/subscription.dart';
import 'package:anoya/core/routing_prefs.dart';
import 'package:anoya/core/rule_set.dart';

Location _loc() => Location(
  id: 'l1',
  label: 'Test',
  proxy: {
    'type': 'vless',
    'server': '1.2.3.4',
    'port': 443,
    'uuid': 'u',
    'network': 'tcp',
    'udp': true,
    'tls': true,
    'servername': 's.example.com',
    'client-fingerprint': 'chrome',
    'reality-opts': {'public-key': 'PK', 'short-id': 'sid'},
  },
);

void main() {
  test('geoip rule renders GEOIP with country upcased and no-resolve', () {
    final yaml = mihomoTunConfigYaml(
      _loc(),
      routing: const Routing(
        mode: 'full',
        rules: [
          RoutingRule(
            type: 'geoip',
            values: ['ru'],
            action: 'direct',
            noResolve: true,
          ),
        ],
      ),
    );
    expect(yaml, contains('  - GEOIP,RU,DIRECT,no-resolve'));
    expect(yaml, contains('geodata-mode: false'));
    expect(yaml, contains('geo-auto-update: false'));
  });

  test('a geosite rule matches through its compiled list, never GEOSITE', () {
    final withGeo = mihomoTunConfigYaml(
      _loc(),
      routing: const Routing(
        mode: 'full',
        rules: [
          RoutingRule(type: 'geosite', values: ['netflix'], action: 'direct'),
        ],
      ),
      geositeFiles: const {
        'netflix': GeositeFiles(domains: '/home/geosite/gs-netflix.txt'),
      },
    );
    expect(withGeo, contains('  - "RULE-SET,gs0,DIRECT"'));
    expect(withGeo, isNot(contains('GEOSITE')));
    expect(
      withGeo,
      isNot(contains('geodata-mode')),
      reason: 'a GEOSITE rule makes mihomo build all of geosite:cn first',
    );

    final without = mihomoTunConfigYaml(
      _loc(),
      routing: const Routing(
        mode: 'full',
        rules: [
          RoutingRule(
            type: 'domain-suffix',
            values: ['a.com'],
            action: 'proxy',
          ),
        ],
      ),
    );
    expect(without, isNot(contains('geodata-mode')));
  });

  test('invalid geo values are skipped, never interpolated', () {
    final yaml = mihomoTunConfigYaml(
      _loc(),
      routing: const Routing(
        mode: 'full',
        rules: [
          RoutingRule(type: 'geoip', values: ['rus'], action: 'direct'),
          RoutingRule(type: 'geosite', values: ['Net flix'], action: 'direct'),
        ],
      ),
    );
    expect(yaml, isNot(contains('GEOIP')));
    expect(yaml, isNot(contains('GEOSITE')));
  });

  test('a service tag renders as GEOIP, unlike any other word', () {
    final yaml = mihomoTunConfigYaml(
      _loc(),
      routing: const Routing(
        mode: 'split',
        rules: [
          RoutingRule(
            type: 'geoip',
            values: ['telegram'],
            action: 'proxy',
            noResolve: true,
          ),
          RoutingRule(type: 'geoip', values: ['youtube'], action: 'proxy'),
        ],
      ),
    );
    expect(yaml, contains('  - GEOIP,TELEGRAM,PROXY,no-resolve'));
    expect(yaml, isNot(contains('YOUTUBE')));
  });

  test('LAN direct rules render as IP-CIDR direct with no-resolve', () {
    final yaml = mihomoTunConfigYaml(
      _loc(),
      routing: Routing(mode: 'full', rules: kLanDirectRules),
    );
    expect(yaml, contains('  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve'));
    expect(yaml, contains('  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve'));
    expect(
      yaml.indexOf('IP-CIDR,10.0.0.0/8'),
      lessThan(yaml.indexOf('MATCH,PROXY')),
    );
  });

  test('RuleSet json round-trip and toRouting', () {
    const set = RuleSet(
      id: 'work',
      name: 'Work',
      mode: RoutingMode.split,
      rules: [
        RoutingRule(
          type: 'geoip',
          values: ['ru'],
          action: 'direct',
          noResolve: true,
        ),
        RoutingRule(
          type: 'domain-suffix',
          values: ['corp.example.com'],
          action: 'proxy',
        ),
      ],
    );
    final restored = RuleSet.fromJson(set.toJson());
    expect(restored.name, 'Work');
    expect(restored.mode, RoutingMode.split);
    expect(restored.rules.length, 2);
    expect(restored.rules.first.noResolve, true);
    expect(restored.toRouting().mode, 'split');
    expect(set.rules.any((r) => r.needsGeoData), true);
  });

  group('detectInput', () {
    test('share link → link with label', () {
      final d = detectInput('vless://uuid@1.2.3.4:443?type=tcp#Tokyo');
      expect(d!.kind, InputKind.link);
      expect(d.label, contains('Tokyo'));
    });

    test('https URL → subscriptionUrl', () {
      final d = detectInput('https://sub.example.com/s/abc');
      expect(d!.kind, InputKind.subscriptionUrl);
      expect(d.label, contains('sub.example.com'));
    });

    test('raw multi-server text → subscriptionText with count', () {
      const text =
          'vless://u1@1.2.3.4:443?type=tcp#A\nvless://u2@5.6.7.8:443?type=tcp#B';
      final d = detectInput(text);
      expect(d!.kind, InputKind.subscriptionText);
    });

    test('garbage → null', () {
      expect(detectInput('hello world'), isNull);
      expect(detectInput(''), isNull);
    });
  });

  group('whyUnusable', () {
    test('a scheme we have no protocol for', () {
      expect(
        whyUnusable('snell://a:b@h.example:443'),
        'snell:// isn’t supported',
      );
    });

    test(
      'a link of ours that will not parse, even with a stray word after it',
      () {
        expect(
          whyUnusable('vless://asdasd123 1212312'),
          'vless:// link can’t be read',
        );
        expect(
          whyUnusable('vless://asdasd123 1212312'),
          isNot(contains('asdasd')),
        );
      },
    );

    test('a transport the engine cannot run is named as the transport', () {
      expect(
        whyUnusable('vless://u@h.example:443?type=kcp'),
        'vless over kcp isn’t supported',
      );
    });

    test('a plugin already names its protocol', () {
      expect(
        whyUnusable('ss://YWVzLTI1Ni1nY206cHc@h.example:8388?plugin=kcptun'),
        'ss+kcptun isn’t supported',
      );
    });

    test('vpn:// that is not a subscription key', () {
      expect(whyUnusable('vpn://nonsense'), 'Not a subscription key');
    });

    test('everything else, and nothing for an empty field', () {
      expect(whyUnusable('hello world'), 'Not a link or subscription');
      expect(whyUnusable('https://'), 'Not a link or subscription');
      expect(whyUnusable('   '), isNull);
    });
  });

  group('local network direct', () {
    test('a private network a rule names is not swallowed by it', () {
      final r = withLanDirect(
        const Routing(
          mode: 'split',
          rules: [
            RoutingRule(
              type: 'ip-cidr',
              values: ['10.20.0.0/16', '203.0.113.0/24'],
              action: 'proxy',
            ),
            RoutingRule(
              type: 'domain-suffix',
              values: ['corp.example'],
              action: 'proxy',
            ),
          ],
        ),
      );
      expect(r.rules.first.values, ['10.20.0.0/16']);
      expect(r.rules.indexWhere((x) => x.values.contains('10.0.0.0/8')), 1);
      expect(r.rules[r.rules.length - 2].values, ['203.0.113.0/24']);
      expect(r.rules.last.type, 'domain-suffix');
    });

    test('everything else private still goes direct first', () {
      final r = withLanDirect(const Routing(mode: 'full', rules: []));
      expect(r.rules, kLanDirectRules);
      expect(withinLan('192.168.1.0/24'), isTrue);
      expect(withinLan('10.0.0.0/7'), isFalse);
      expect(withinLan('2001:db8::/32'), isFalse);
    });
  });
}
