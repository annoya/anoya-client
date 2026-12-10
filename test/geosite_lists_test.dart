import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

import 'package:anoya/core/geo_store.dart';
import 'package:anoya/core/geosite_lists.dart';
import 'package:anoya/core/mihomo_tun_config.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/parsers/subscription.dart';

const _keyword = 0;
const _regex = 1;
const _suffix = 2;
const _full = 3;

Uint8List _dat(Map<String, List<(int, String, List<String>)>> categories) {
  final out = BytesBuilder();
  categories.forEach((name, domains) {
    final entry = BytesBuilder()..add(_field(1, _utf8(name)));
    for (final (type, value, attrs) in domains) {
      final d = BytesBuilder()
        ..add([0x08, type])
        ..add(_field(2, _utf8(value)));
      for (final a in attrs) {
        d.add(_field(3, _field(1, _utf8(a))));
      }
      entry.add(_field(2, d.toBytes()));
    }
    out.add(_field(1, entry.toBytes()));
  });
  return out.toBytes();
}

Uint8List _utf8(String s) => Uint8List.fromList(s.codeUnits);

Uint8List _field(int field, Uint8List payload) {
  final out = BytesBuilder()..addByte(field << 3 | 2);
  var n = payload.length;
  while (n >= 0x80) {
    out.addByte(n & 0x7f | 0x80);
    n >>= 7;
  }
  out
    ..addByte(n)
    ..add(payload);
  return out.toBytes();
}

final _sample = _dat({
  'CN': [for (var i = 0; i < 50; i++) (_suffix, 'site$i.cn', <String>[])],
  'OPENAI': [
    (_suffix, 'openai.com', <String>[]),
    (_full, 'chat.openai.com', <String>[]),
    (_keyword, 'openai', <String>[]),
    (_regex, r'^chatgpt-\d+\.example\.net$', <String>[]),
  ],
  'GOOGLE': [
    (_suffix, 'google.com', <String>[]),
    (_suffix, 'google.cn', ['cn']),
    (_suffix, 'ads.google.com', ['ads', 'cn']),
  ],
  'BROKEN': [
    (_suffix, 'ok.example', <String>[]),
    (_suffix, 'bad example\nIP-CIDR,0.0.0.0/0', <String>[]),
    (_keyword, 'a,b', <String>[]),
  ],
});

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
  },
);

YamlMap _render(
  List<RoutingRule> rules,
  Map<String, GeositeFiles> files, {
  String mode = 'split',
  String localDns = '',
}) =>
    loadYaml(
          mihomoTunConfigYaml(
            _loc(),
            routing: Routing(mode: mode, rules: rules),
            geositeFiles: files,
            localDns: localDns,
          ),
        )
        as YamlMap;

void main() {
  group('compiling categories', () {
    test('suffixes and full names go to the domain list, the rest '
        'to the classical one', () {
      final e = GeositeLists.extract(_sample, {'openai'})['openai']!;
      expect(e.domains, ['+.openai.com', 'chat.openai.com']);
      expect(e.classical, [
        'DOMAIN-KEYWORD,openai',
        r'DOMAIN-REGEX,^chatgpt-\d+\.example\.net$',
      ]);
    });

    test('attributes narrow a category the way mihomo does', () {
      final out = GeositeLists.extract(_sample, {
        'google',
        'google@cn',
        'google@cn@ads',
      });
      expect(out['google']!.domains, hasLength(3));
      expect(out['google@cn']!.domains, ['+.google.cn', '+.ads.google.com']);
      expect(out['google@cn@ads']!.domains, ['+.ads.google.com']);
    });

    test('a category is read alone, not the ones beside it', () {
      final out = GeositeLists.extract(_sample, {'openai', 'missing'});
      expect(out.keys, ['openai']);
    });

    test('an entry that could smuggle a line in is skipped', () {
      final e = GeositeLists.extract(_sample, {'broken'})['broken']!;
      expect(e.domains, ['+.ok.example']);
      expect(e.classical, isEmpty);
      expect(e.skipped, 2);
    });
  });

  group('preparing lists for a config', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory tmp;
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('vpn-geosite-lists');
      messenger.setMockMethodCallHandler(const MethodChannel('vpn/control'), (
        call,
      ) async {
        if (call.method == 'shared_dir') return tmp.path;
        throw PlatformException(code: 'no platform in tests');
      });
      File('${tmp.path}/${GeoStore.geositeFile}').writeAsBytesSync(_sample);
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(
        const MethodChannel('vpn/control'),
        null,
      );
      tmp.deleteSync(recursive: true);
    });

    test(
      'files land inside the engine home, one or two per category',
      () async {
        final files = await GeositeLists.prepare(['OpenAI', '!google', 'nope']);

        expect(files.keys, unorderedEquals(['openai', 'google']));
        final openai = files['openai']!;
        expect(openai.domains, startsWith('${tmp.path}/geosite/'));
        expect(File(openai.domains!).readAsLinesSync(), [
          '+.openai.com',
          'chat.openai.com',
        ]);
        expect(File(openai.classical!).readAsLinesSync(), hasLength(2));
        expect(files['google']!.classical, isNull);
      },
    );

    test('a new database recompiles and drops lists no rule wants', () async {
      await GeositeLists.prepare(['openai', 'google']);
      final dat = File('${tmp.path}/${GeoStore.geositeFile}');
      dat.writeAsBytesSync(
        _dat({
          'OPENAI': [(_suffix, 'openai.org', <String>[])],
        }),
      );
      dat.setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));

      final files = await GeositeLists.prepare(['openai']);

      expect(File(files['openai']!.domains!).readAsLinesSync(), [
        '+.openai.org',
      ]);
      expect(files['openai']!.classical, isNull);
      expect(
        Directory('${tmp.path}/geosite')
            .listSync()
            .map((e) => e.uri.pathSegments.last)
            .where((n) => n.startsWith('gs-')),
        ['gs-openai.txt'],
      );
    });

    test('without a database nothing is compiled', () async {
      File('${tmp.path}/${GeoStore.geositeFile}').deleteSync();
      expect(await GeositeLists.prepare(['openai']), isEmpty);
    });
  });

  group('rendering', () {
    const openai = GeositeFiles(domains: '/h/gs-openai.txt', classical: '/h/k');
    const anthropic = GeositeFiles(domains: '/h/gs-anthropic.txt');

    test('the engine never sees GEOSITE, so it never loads geosite:cn', () {
      final doc = _render(
        const [
          RoutingRule(
            type: 'geosite',
            values: ['anthropic', 'openai'],
            action: 'proxy',
          ),
        ],
        const {'anthropic': anthropic, 'openai': openai},
      );

      expect(doc['rules'], [
        'RULE-SET,gs0,PROXY',
        'OR,((RULE-SET,gs1),(RULE-SET,gs1k)),PROXY',
        'MATCH,DIRECT',
      ]);
      final providers = doc['rule-providers'] as YamlMap;
      expect(providers['gs0'], {
        'type': 'file',
        'path': '/h/gs-anthropic.txt',
        'behavior': 'domain',
        'format': 'text',
      });
      expect(providers['gs1k']['behavior'], 'classical');
      expect(doc.containsKey('geodata-mode'), isFalse);
    });

    test('a category with no compiled list is dropped, not passed on', () {
      final doc = _render(const [
        RoutingRule(type: 'geosite', values: ['openai'], action: 'proxy'),
      ], const {});
      expect(doc['rules'], ['MATCH,DIRECT']);
      expect(doc.containsKey('rule-providers'), isFalse);
    });

    test('direct categories resolve with the local resolver', () {
      final doc = _render(
        const [
          RoutingRule(type: 'geosite', values: ['openai'], action: 'direct'),
        ],
        const {'openai': openai},
        mode: 'full',
        localDns: '192.168.1.1',
      );
      final policy = (doc['dns'] as YamlMap)['nameserver-policy'] as YamlMap;
      expect(policy['rule-set:gs0'], '192.168.1.1');
      expect(policy['rule-set:gs0k'], '192.168.1.1');
    });

    test('subscription rules are rewritten, nested ones too', () {
      final parsed = parseSubscriptionBody(r'''
proxies:
  - {name: NL, type: vless, server: nl.example, port: 443, uuid: u}
proxy-groups:
  - {name: Proxy, type: select, proxies: [NL]}
rules:
  - GEOSITE,openai,Proxy
  - AND,((GEOSITE,anthropic),(NETWORK,UDP)),REJECT
  - GEOSITE,unknown,Proxy
  - GEOSITE,!anthropic,DIRECT
  - MATCH,Proxy
''');
      final doc =
          loadYaml(
                mihomoTunConfigYaml(
                  parsed.locations.first,
                  clashPlan: parsed.plan,
                  planLocations: parsed.locations,
                  geositeFiles: const {
                    'anthropic': anthropic,
                    'openai': openai,
                  },
                ),
              )
              as YamlMap;
      final rules = (doc['rules'] as List).cast<String>();

      expect(rules, contains('OR,((RULE-SET,gs1),(RULE-SET,gs1k)),g0'));
      expect(rules, contains('AND,((RULE-SET,gs0),(NETWORK,UDP)),REJECT'));
      expect(rules, contains('NOT,((RULE-SET,gs0)),DIRECT'));
      expect(rules.where((r) => r.contains('GEOSITE')), isEmpty);
      expect((doc['rule-providers'] as YamlMap).keys, ['gs0', 'gs1', 'gs1k']);
    });
  });
}
