import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:anoya/core/app_error.dart';
import 'package:anoya/core/clash_plan.dart';
import 'package:anoya/core/profiles/config_source.dart';
import 'package:anoya/core/log.dart';
import 'package:anoya/core/norm_config.dart';
import 'package:anoya/core/parsers/share_link.dart';
import 'package:anoya/core/parsers/subscription.dart';

void main() {
  group('a provider that adds or reorders servers', () {
    Map<String, String> ids(String body) => {
      for (final l in parseSubscriptionBody(body).locations) l.label: l.id,
    };

    test('a Clash server keeps its id', () {
      final before = ids('''
proxies:
  - {name: DE, type: vless, server: de.example, port: 443, uuid: u}
  - {name: NL, type: vless, server: nl.example, port: 443, uuid: u}
''');
      final after = ids('''
proxies:
  - {name: FR, type: vless, server: fr.example, port: 443, uuid: u}
  - {name: NL, type: vless, server: nl.example, port: 443, uuid: u}
  - {name: DE, type: vless, server: de.example, port: 443, uuid: u}
''');

      expect(after['DE'], before['DE']);
      expect(after['NL'], before['NL']);
      expect(after.values.toSet(), hasLength(3));
    });

    test('a sing-box server keeps its id', () {
      String body(List<String> tags) => jsonEncode({
        'outbounds': [
          for (final t in tags)
            {
              'type': 'vless',
              'tag': t,
              'server': '$t.example',
              'server_port': 443,
              'uuid': '2f1c3c0e-8a5b-4c1d-9e2f-0a1b2c3d4e5f',
            },
        ],
      });

      final before = ids(body(['de', 'nl']));
      final after = ids(body(['fr', 'nl', 'de']));

      expect(after['de'], before['de']);
      expect(after['nl'], before['nl']);
    });

    test('two servers with one name still get ids of their own', () {
      final servers = parseSubscriptionBody('''
proxies:
  - {name: DE, type: vless, server: a.example, port: 443, uuid: u}
  - {name: DE, type: vless, server: b.example, port: 443, uuid: u}
''').locations;

      expect(servers.map((l) => l.id).toSet(), hasLength(2));
    });
  });

  test('a base64 body wrapped at 76 columns is still a list of servers', () {
    final links = [
      for (var i = 0; i < 4; i++)
        'vless://2f1c3c0e-8a5b-4c1d-9e2f-0a1b2c3d4e5f@h$i.example:443'
            '?security=none#Server%20$i',
    ].join('\n');
    final encoded = base64.encode(utf8.encode(links));
    final wrapped = [
      for (var i = 0; i < encoded.length; i += 76)
        encoded.substring(i, (i + 76).clamp(0, encoded.length)),
    ].join('\n');

    expect(wrapped.split('\n').length, greaterThan(1));
    expect(parseSubscriptionBody('$wrapped\n').locations, hasLength(4));
  });

  group('xray json', () {
    const body = '''
[
  {"remarks": "🇩🇪 Germany",
   "outbounds": [
     {"tag": "proxy", "protocol": "vless",
      "settings": {"vnext": [{"address": "de.example", "port": 443,
        "users": [{"id": "uuid-1", "flow": "xtls-rprx-vision", "encryption": "none"}]}]},
      "streamSettings": {"network": "tcp", "security": "reality",
        "realitySettings": {"publicKey": "PK", "shortId": "s1", "serverName": "www.example",
          "fingerprint": "chrome"}}},
     {"tag": "direct", "protocol": "freedom"},
     {"tag": "block", "protocol": "blackhole"}
   ]},
  {"remarks": "🇳🇱 Netherlands",
   "outbounds": [
     {"tag": "proxy", "protocol": "trojan",
      "settings": {"servers": [{"address": "nl.example", "port": 8443, "password": "pw"}]},
      "streamSettings": {"network": "ws", "security": "tls",
        "tlsSettings": {"serverName": "nl.example", "alpn": ["h2", "http/1.1"]},
        "wsSettings": {"path": "/ws", "headers": {"Host": "nl.example"}}}}
   ]}
]''';

    test('one server written flat, without vnext, is read the same', () {
      final p = parseSubscriptionBody('''
[{"remarks": "flat", "outbounds": [
  {"tag": "proxy", "protocol": "vless",
   "settings": {"address": "de.example", "port": 443, "id": "uuid-1",
     "flow": "xtls-rprx-vision", "encryption": "none"},
   "streamSettings": {"network": "tcp", "security": "tls",
     "tlsSettings": {"serverName": "de.example"}}}]},
 {"remarks": "flat vmess", "outbounds": [
  {"tag": "proxy", "protocol": "vmess",
   "settings": {"address": "vm.example", "port": 443, "id": "uuid-2",
     "security": "auto"},
   "streamSettings": {"network": "ws", "security": "tls",
     "tlsSettings": {"serverName": "vm.example"},
     "wsSettings": {"path": "/ws"}}}]}]''');
      expect(p.unsupported, isEmpty);
      final vless = p.locations.first.proxy;
      expect(vless['server'], 'de.example');
      expect(vless['port'], 443);
      expect(vless['uuid'], 'uuid-1');
      expect(vless['flow'], 'xtls-rprx-vision');
      final vmess = p.locations.last.proxy;
      expect(vmess['uuid'], 'uuid-2');
      expect(vmess['cipher'], 'auto');
    });

    test('a hysteria outbound of version 2 is hysteria2, mask included', () {
      final p = parseSubscriptionBody('''
[{"remarks": "hy2", "outbounds": [
  {"tag": "proxy", "protocol": "hysteria",
   "settings": {"address": "hy.example", "port": 4443, "version": 2},
   "streamSettings": {"network": "hysteria", "security": "tls",
     "hysteriaSettings": {"auth": "secret", "version": 2},
     "tlsSettings": {"serverName": "hy.example", "alpn": ["h3"]},
     "finalmask": {"udp": [{"type": "salamander",
       "settings": {"password": "mask"}}]}}}]},
 {"remarks": "hy1", "outbounds": [
  {"tag": "proxy", "protocol": "hysteria",
   "settings": {"address": "old.example", "port": 443, "version": 1}}]}]''');
      expect(p.unsupported, {'hysteria': 1});
      final hy = p.locations.single.proxy;
      expect(hy['type'], 'hysteria2');
      expect(hy['server'], 'hy.example');
      expect(hy['port'], 4443);
      expect(hy['password'], 'secret');
      expect(hy['sni'], 'hy.example');
      expect(hy['alpn'], ['h3']);
      expect(hy['obfs'], 'salamander');
      expect(hy['obfs-password'], 'mask');
    });

    test('every config in the array is one server, named by its remarks', () {
      final p = parseSubscriptionBody(body);
      expect(p.format, SubscriptionFormat.xray);
      expect(p.locations.map((l) => l.label), [
        '🇩🇪 Germany',
        '🇳🇱 Netherlands',
      ]);
    });

    test('reality, vision flow and fingerprint survive the translation', () {
      final de = parseSubscriptionBody(body).locations.first.proxy;
      expect(de['type'], 'vless');
      expect(de['server'], 'de.example');
      expect(de['port'], 443);
      expect(de['uuid'], 'uuid-1');
      expect(de['flow'], 'xtls-rprx-vision');
      expect(de['tls'], isTrue);
      expect(de['servername'], 'www.example');
      expect(de['client-fingerprint'], 'chrome');
      expect(de['reality-opts'], {'public-key': 'PK', 'short-id': 's1'});
    });

    test('xhttp settings reach the engine whether or not they sit in extra', () {
      String outbound(String xhttp) => '''
{"remarks": "CDN", "outbounds": [{"tag": "proxy", "protocol": "vless",
  "settings": {"vnext": [{"address": "cdn.example", "port": 443,
    "users": [{"id": "u", "encryption": "none"}]}]},
  "streamSettings": {"network": "xhttp", "security": "tls",
    "xhttpSettings": $xhttp}}]}''';
      Map opts(String xhttp) =>
          parseSubscriptionBody(
                outbound(xhttp),
              ).locations.single.proxy['xhttp-opts']
              as Map;

      final top = opts(
        '{"path": "/x", "mode": "packet-up", "xPaddingBytes": 100, '
        '"sessionPlacement": "query", "seqPlacement": "header"}',
      );
      expect(top['path'], '/x');
      expect(top['x-padding-bytes'], 100);
      expect(top['session-placement'], 'query');
      expect(top['seq-placement'], 'header');

      final extra = opts(
        '{"path": "/x", "sessionPlacement": "query", '
        '"extra": {"uplinkHTTPMethod": "PUT"}}',
      );
      expect(extra['uplink-http-method'], 'PUT');
      expect(
        extra.containsKey('session-placement'),
        isFalse,
        reason:
            'Xray ignores everything but host, path and mode once extra is set',
      );

      final sessionId = opts(
        '{"path": "/x", "mode": "packet-up", "sessionIDPlacement": "query", '
        '"sessionIDKey": "sid", "sessionIDTable": "base36", '
        '"sessionIDLength": 12}',
      );
      expect(sessionId['session-placement'], 'query');
      expect(sessionId['session-key'], 'sid');
      expect(sessionId['session-table'], 'base36');
      expect(sessionId['session-length'], 12);
    });

    test('the transport is mapped, not passed through', () {
      final nl = parseSubscriptionBody(body).locations[1].proxy;
      expect(nl['type'], 'trojan');
      expect(nl['network'], 'ws');
      expect(
        nl['sni'],
        'nl.example',
        reason: 'trojan names it sni, not servername',
      );
      expect(nl['alpn'], ['h2', 'http/1.1']);
      expect(nl['ws-opts'], {
        'path': '/ws',
        'headers': {'Host': 'nl.example'},
      });
    });

    test('plumbing outbounds are not counted as unsupported servers', () {
      expect(parseSubscriptionBody(body).unsupported, isEmpty);
    });

    test('a protocol we have no adapter for is counted, with its own name', () {
      const wg = '''
{"outbounds": [{"tag": "w", "protocol": "wireguard", "settings": {"peers": []}}]}''';
      final p = parseSubscriptionBody(wg);
      expect(p.format, SubscriptionFormat.xray);
      expect(p.locations, isEmpty);
      expect(p.unsupported, {'wireguard': 1});
    });

    group('a config with a balancer', () {
      String vless(String tag, String host) =>
          '''
{"tag": "$tag", "protocol": "vless",
 "settings": {"vnext": [{"address": "$host", "port": 443, "users": [{"id": "u"}]}]},
 "streamSettings": {"network": "tcp", "security": "reality",
   "realitySettings": {"publicKey": "PK", "serverName": "sni.example"}}}''';

      final balanced =
          '''
[
  {"remarks": "Auto",
   "outbounds": [${vless('proxy-a', 'a.example')}, ${vless('proxy-b', 'b.example')},
     {"tag": "direct", "protocol": "freedom"}],
   "routing": {"balancers": [{"tag": "Auto_Balancer", "selector": ["proxy"],
     "strategy": {"type": "leastLoad"}}]},
   "burstObservatory": {"subjectSelector": ["proxy"],
     "pingConfig": {"destination": "https://probe.example/204", "interval": "2m"}}},
  {"remarks": "A", "outbounds": [${vless('proxy', 'a.example')}]}
]''';

      test('is one url-test group named by its remarks', () {
        final p = parseSubscriptionBody(balanced);
        final g = p.groups.single;
        expect(g.name, 'Auto');
        expect(g.type, 'url-test');
        expect(g.testUrl, 'https://probe.example/204');
        expect(g.intervalSeconds, 120);
        expect(
          p.locations.map((l) => l.label),
          isNot(contains('Auto')),
          reason: 'the members are not servers named after the group',
        );
      });

      test('reuses a standalone server with the same settings', () {
        final p = parseSubscriptionBody(balanced);
        final byId = {for (final l in p.locations) l.id: l.label};
        expect(p.locations.map((l) => l.label), ['A', 'b.example:443']);
        expect(p.groups.single.members.map((id) => byId[id]), [
          'A',
          'b.example:443',
        ]);
      });

      test('that picks a single server stays a plain server', () {
        final p = parseSubscriptionBody('''
{"remarks": "Solo", "outbounds": [${vless('proxy', 'a.example')}],
 "routing": {"balancers": [{"tag": "b", "selector": ["proxy"]}]}}''');
        expect(p.groups, isEmpty);
        expect(p.locations.single.label, 'Solo');
      });

      test(
        'over the hops of a chain is not a group, only the egress shows',
        () {
          final p = parseSubscriptionBody(
            '''
{"remarks": "DE", "outbounds": [${vless('proxy', 'de.example')},
  ${vless('bridge', 'ru1.example')}, ${vless('bridge-2', 'ru2.example')},
  {"tag": "LOOP-BRIDGE", "protocol": "loopback"}],
 "routing": {"balancers": [{"tag": "Super_Balancer", "selector": ["bridge"]}]}}''',
          );
          expect(p.groups, isEmpty);
          expect(p.locations.single.label, 'DE');
          expect(p.locations.single.proxy['server'], 'de.example');
        },
      );
    });
  });

  group('sing-box', () {
    const body = '''
{"outbounds": [
  {"tag": "→ Provider", "type": "selector", "outbounds": ["a", "b"]},
  {"tag": "a", "type": "vless", "server": "a.example", "server_port": 443, "uuid": "u1",
   "flow": "xtls-rprx-vision",
   "tls": {"enabled": true, "server_name": "sni.example", "utls": {"enabled": true,
     "fingerprint": "chrome"}, "reality": {"enabled": true, "public_key": "PK",
     "short_id": "s1"}}},
  {"tag": "b", "type": "hysteria2", "server": "b.example", "server_port": 8443,
   "password": "pw", "tls": {"enabled": true, "server_name": "b.example"},
   "obfs": {"type": "salamander", "password": "op"}},
  {"tag": "c", "type": "wireguard", "server": "c.example", "server_port": 51820},
  {"tag": "direct", "type": "direct"}
]}''';

    test('the selector is not a server', () {
      final p = parseSubscriptionBody(body);
      expect(p.format, SubscriptionFormat.singbox);
      expect(p.locations.map((l) => l.label), ['a', 'b']);
      expect(p.unsupported, {'wireguard': 1});
    });

    test('reality and utls are read out of the single tls object', () {
      final a = parseSubscriptionBody(body).locations.first.proxy;
      expect(a['tls'], isTrue);
      expect(a['servername'], 'sni.example');
      expect(a['client-fingerprint'], 'chrome');
      expect(a['reality-opts'], {'public-key': 'PK', 'short-id': 's1'});
      expect(a['flow'], 'xtls-rprx-vision');
    });

    test('hysteria2 keeps its obfuscation', () {
      final b = parseSubscriptionBody(body).locations[1].proxy;
      expect(b['type'], 'hysteria2');
      expect(b['sni'], 'b.example');
      expect(b['obfs'], 'salamander');
      expect(b['obfs-password'], 'op');
    });

    test('tls off means tls off', () {
      const plain = '''
{"outbounds": [{"tag": "p", "type": "vmess", "server": "p.example",
  "server_port": 80, "uuid": "u", "security": "auto"}]}''';
      expect(
        parseSubscriptionBody(plain).locations.single.proxy['tls'],
        isFalse,
      );
    });

    test('http transport means HTTP/2 here, which the engine calls h2', () {
      const h2 = '''
{"outbounds": [{"tag": "p", "type": "vless", "server": "p.example", "server_port": 443,
  "uuid": "u", "tls": {"enabled": true},
  "transport": {"type": "http", "path": "/p", "host": ["p.example"]}}]}''';
      final proxy = parseSubscriptionBody(h2).locations.single.proxy;
      expect(proxy['network'], 'h2');
      expect(proxy['h2-opts'], isNotNull);
    });
  });

  group('shadowsocks links', () {
    test('SIP002 with the method and password in the clear', () {
      final proxy = parseSubscriptionBody(
        'ss://2022-blake3-aes-256-gcm:YctPZ6U7xPPcU%2Bgp3u%2B0tx%2FtRizJN9K8y%2BuKlW2qjlI%3D@h.example:8388#SS',
      ).locations.single.proxy;

      expect(proxy['cipher'], '2022-blake3-aes-256-gcm');
      expect(proxy['password'], 'YctPZ6U7xPPcU+gp3u+0tx/tRizJN9K8y+uKlW2qjlI=');
      expect(proxy['port'], 8388);
    });

    test('a name with a bare percent sign does not drop the server', () {
      final servers = parseSubscriptionBody(
        'ss://YWVzLTI1Ni1nY206cHc@h.example:8388#50% off',
      ).locations;

      expect(servers.single.label, '50% off');
    });
  });

  group('shadowsocks plugins', () {
    test('simple-obfs becomes the engine\'s obfs plugin', () {
      const link =
          'ss://YWVzLTI1Ni1nY206cHc@h.example:8388?plugin=obfs-local%3Bobfs%3Dhttp%3Bobfs-host%3Dbing.com#SS';
      final proxy = parseShareLink(link).location!.proxy;
      expect(proxy['plugin'], 'obfs');
      expect(proxy['plugin-opts'], {'mode': 'http', 'host': 'bing.com'});
    });

    test('v2ray-plugin carries its websocket options', () {
      const link =
          'ss://YWVzLTI1Ni1nY206cHc@h.example:8388?plugin=v2ray-plugin%3Bmode%3Dwebsocket%3Btls%3Bhost%3Dh.example%3Bpath%3D%2Fws#SS';
      final proxy = parseShareLink(link).location!.proxy;
      expect(proxy['plugin'], 'v2ray-plugin');
      expect(proxy['plugin-opts'], {
        'mode': 'websocket',
        'host': 'h.example',
        'path': '/ws',
        'tls': true,
      });
    });

    test('a plugin the engine cannot run is reported, not dropped', () {
      const link =
          'ss://YWVzLTI1Ni1nY206cHc@h.example:8388?plugin=shadow-tls%3Bhost%3Dx#SS';
      expect(parseShareLink(link).unsupported, 'ss+shadow-tls');
      const bad =
          'ss://YWVzLTI1Ni1nY206cHc@h.example:8388?plugin=obfs-local%3Bobfs%3Dquic#SS';
      expect(parseShareLink(bad).unsupported, 'ss+obfs (quic)');
    });

    test('a plain ss link is unaffected', () {
      const link = 'ss://YWVzLTI1Ni1nY206cHc@h.example:8388#SS';
      final proxy = parseShareLink(link).location!.proxy;
      expect(proxy.containsKey('plugin'), isFalse);
      expect(proxy['cipher'], 'aes-256-gcm');
    });
  });

  group('what the user is told when nothing came out', () {
    test('a Clash document with an empty list is Clash, not unreadable', () {
      final p = parseSubscriptionBody(
        'proxies: []\nrules:\n  - MATCH,DIRECT\n',
      );
      expect(p.format, SubscriptionFormat.clash);
      expect(p.locations, isEmpty);
      expect(p.unsupported, isEmpty);
    });

    test('a body we cannot identify is unknown, not an empty link list', () {
      for (final body in [
        '<!doctype html><html><body>Not found</body></html>',
        '{"error": "unauthorized"}',
        'complete nonsense',
      ]) {
        final p = parseSubscriptionBody(body);
        expect(p.format, SubscriptionFormat.unknown, reason: body);
        expect(p.locations, isEmpty);
      }
    });

    test('a readable body full of things we cannot run says which', () {
      const body = 'snell://x@h:443#a\nsnell://y@h:443#b\nssr://zzz#c';
      final p = parseSubscriptionBody(body);
      expect(p.format, SubscriptionFormat.links);
      expect(p.locations, isEmpty);
      expect(p.unsupported, {'snell': 2, 'ssr': 1});
      expect(p.total, 3, reason: 'the panel offered three, we can run none');
    });

    test('an import and a refresh are told the same thing', () {
      expect(
        () => requireServers(
          parseSubscriptionBody('proxies: []\n'),
          deviceLimitReached: false,
        ),
        throwsA(isA<SubscriptionFormatException>()),
      );

      final placeholders = parseSubscriptionBody(
        'vless://u@0.0.0.0:1?security=none#Subscription%20expired',
      );
      expect(
        () => requireServers(placeholders, deviceLimitReached: false),
        throwsA(
          isA<SubscriptionFormatException>().having(
            (e) => e.error.line,
            'what the provider wrote',
            contains('Subscription expired'),
          ),
        ),
      );
      expect(
        () => requireServers(placeholders, deviceLimitReached: true),
        returnsNormally,
        reason: 'a device limit has its own message',
      );
    });

    test('entries that point nowhere are a message, not servers', () {
      const body =
          'vless://u@0.0.0.0:1?security=none#Приложение%20не%20поддерживается\n'
          'vless://u@127.0.0.1:1?security=none#Используйте%20Happ';
      final p = parseSubscriptionBody(body);
      expect(p.locations.length, 2);
      expect(p.allPlaceholders, isTrue);
      expect(p.placeholderLines, [
        'Приложение не поддерживается',
        'Используйте Happ',
      ]);
    });

    test('one real server among placeholders is not a message', () {
      const body =
          'vless://u@0.0.0.0:1?security=none#msg\n'
          'vless://u@real.example:443?security=reality&pbk=PK#DE';
      expect(parseSubscriptionBody(body).allPlaceholders, isFalse);
    });
  });

  test('one reality server reads the same in every format', () {
    Map<String, Object?> tlsOf(String body) {
      final proxy = parseSubscriptionBody(body).locations.single.proxy;
      return {
        for (final k in const [
          'tls',
          'servername',
          'client-fingerprint',
          'alpn',
          'skip-cert-verify',
          'reality-opts',
        ])
          if (proxy.containsKey(k)) k: proxy[k],
      };
    }

    final link = tlsOf(
      'vless://u@r.example:443?security=reality&sni=www.example&fp=chrome'
      '&pbk=PK&sid=s1&type=tcp#R',
    );
    final xray = tlsOf('''
{"remarks": "R", "outbounds": [{"tag": "proxy", "protocol": "vless",
  "settings": {"vnext": [{"address": "r.example", "port": 443,
    "users": [{"id": "u", "encryption": "none"}]}]},
  "streamSettings": {"network": "tcp", "security": "reality",
    "realitySettings": {"publicKey": "PK", "shortId": "s1",
      "serverName": "www.example", "fingerprint": "chrome"}}}]}''');
    final singbox = tlsOf('''
{"outbounds": [{"tag": "R", "type": "vless", "server": "r.example",
  "server_port": 443, "uuid": "u",
  "tls": {"enabled": true, "server_name": "www.example",
    "utls": {"enabled": true, "fingerprint": "chrome"},
    "reality": {"enabled": true, "public_key": "PK", "short_id": "s1"}}}]}''');

    expect(link, {
      'tls': true,
      'servername': 'www.example',
      'client-fingerprint': 'chrome',
      'reality-opts': {'public-key': 'PK', 'short-id': 's1'},
    });
    expect(xray, link);
    expect(singbox, link);
  });

  group('what the log says about a body', () {
    test('malformed links are one line, counted, and say whose they were', () {
      Log.clear();
      const uuid = 'd1f8b2c4-aaaa-bbbb-cccc-1234567890ab';
      const body =
          'vless://$uuid@:0?security=none#a\n'
          'vless://$uuid@[::1?security=none#b\n'
          'vless://u@real.example:443?security=reality&pbk=PK#DE';
      final parsed = parseSubscriptionBody(body, source: 'sub.example');
      expect(parsed.locations.length, 1);
      final lines = Log.dump()
          .split('\n')
          .where((l) => l.contains('malformed'))
          .toList();
      expect(lines, hasLength(1), reason: 'one line per body, not per link');
      expect(lines.single, contains('sub.example'));
      expect(lines.single, contains('2 malformed'));
      expect(
        lines.single,
        isNot(contains(uuid)),
        reason: 'the userinfo is the credential; only the reason may be logged',
      );
    });
  });

  test('a body parsed off the UI isolate brings its log lines back', () async {
    Log.clear();
    const body =
        'vless://u@:0?security=none#a\n'
        'vless://u@real.example:443?security=reality&pbk=PK#DE';
    final parsed = await parseSubscriptionBodyInBackground(
      body,
      source: 'sub.example',
    );
    expect(parsed.locations.single.label, 'DE');
    expect(Log.dump(), contains('sub.example: subscription: 1 malformed'));
  });

  group('clash proxy-providers', () {
    test(
      'use scopes identical names, include-all spans lists and inline servers',
      () async {
        final parsed = await parseSubscriptionBodyInBackground('''
proxies: [{name: NL, type: trojan, server: nl.example, port: 443}]
proxy-providers:
  one: {type: http, url: https://one.example/list}
  two: {type: http, url: https://two.example/list}
proxy-groups:
  - {name: All, type: url-test, include-all: true}
  - {name: Exit, type: fallback, use: [two]}
rules:
  - DOMAIN,example.org,All
  - MATCH,Exit
''', source: 'sub.example');
        final merged = await withProxyProviders(
          parsed,
          client: MockClient(
            (req) async => http.Response(
              'proxies: [{name: NL, type: trojan, server: ${req.url.host}, port: 443}]',
              200,
            ),
          ),
        );
        final ids = merged.locations.map((l) => l.id).toList();
        expect(ids.toSet(), hasLength(3));
        expect(merged.plan!.group('Exit')!.members, [ids.last]);
        expect(merged.plan!.group('All')!.members, ids);
        expect(merged.groups.last.members, [ids.last]);
        final failed = await withProxyProviders(
          parsed,
          client: MockClient((_) async => http.Response('', 503)),
        );
        expect(failed.plan!.catchAll, ClashPlan.block);
      },
    );
    test(
      'a document that only points at its servers is still a subscription',
      () {
        const body = '''
proxy-providers:
  main:
    type: http
    url: "https://lists.example/proxies.yaml"
    interval: 3600
  local:
    type: file
    path: ./p.yaml
  insecure:
    type: http
    url: "http://lists.example/p.yaml"
''';
        final p = parseSubscriptionBody(body);
        expect(p.format, SubscriptionFormat.clash);
        expect(
          p.providers.map((e) => e.name),
          ['main'],
          reason:
              'a file lives on the author\'s disk and http can be rewritten',
        );
        expect(
          p.locations,
          isEmpty,
          reason: 'the fetch belongs to the network layer',
        );
      },
    );

    test(
      'the lists bring servers; the document keeps its DNS and groups',
      () async {
        const body = '''
dns:
  nameserver:
    - tls://9.9.9.9
proxies:
  - {name: NL, type: vless, server: nl.example, port: 443, uuid: u, tls: true,
     servername: nl.example, reality-opts: {public-key: PK}}
proxy-providers:
  main:
    type: http
    url: "https://lists.example/proxies.yaml"
proxy-groups:
  - name: Auto
    type: url-test
    proxies: [NL]
    url: https://cp.cloudflare.com
''';
        const list = '''
proxies:
  - {name: DE, type: vless, server: de.example, port: 443, uuid: u, tls: true,
     servername: de.example, reality-opts: {public-key: PK}}
''';
        final client = MockClient((req) async => http.Response(list, 200));
        final merged = await withProxyProviders(
          parseSubscriptionBody(body),
          client: client,
        );
        expect(merged.locations.map((l) => l.label), ['NL', 'DE']);
        expect(
          merged.dns,
          ['tls://9.9.9.9'],
          reason:
              'a document with proxy-providers used to lose its resolvers here',
        );
        expect(merged.groups.map((g) => g.name), [
          'Auto',
        ], reason: 'and its groups');
      },
    );
  });

  group('what the provider calls a server', () {
    test('a description rides in the fragment, base64, after the name', () {
      const link =
          'vless://u@de.example:443?security=none'
          '#🇳🇱%20Нидерланды?serverDescription=0LTQviAxMCDQk9Cx0LjRgi/RgQ%3D%3D';
      final loc = parseShareLink(link).location!;
      expect(
        loc.label,
        '🇳🇱 Нидерланды',
        reason: 'the name stops at the parameters',
      );
      expect(loc.description, 'до 10 Гбит/с');
      expect(
        loc.subtitle,
        'до 10 Гбит/с',
        reason:
            'the description is what the line is for; nothing else is on it',
      );
    });

    test('a name with raw spaces is the whole name, not its first word', () {
      const body =
          'vless://u@a.example:443?security=none#Auto → [🚀 Оптимальная локация]\n'
          'vless://u@b.example:443?security=none#Albania → [🍿 YouTube] '
          'vless://u@c.example:443?security=none#Argentina';
      final labels = parseSubscription(body).map((l) => l.label).toList();
      expect(labels, [
        'Auto → [🚀 Оптимальная локация]',
        'Albania → [🍿 YouTube]',
        'Argentina',
      ]);
    });

    test('a name that merely contains a question mark is left alone', () {
      const link = 'vless://u@de.example:443?security=none#Why%20not%3F';
      final loc = parseShareLink(link).location!;
      expect(loc.label, 'Why not?');
      expect(loc.description, isEmpty);
      expect(loc.subtitle, 'VLESS · TCP · No TLS');
    });

    test('a server without one keeps the protocol', () {
      const link = 'vless://u@de.example:443?security=none#Germany';
      expect(parseShareLink(link).location!.subtitle, 'VLESS · TCP · No TLS');
    });

    test('the JSON formats carry it as text, next to the name', () {
      const xray = '''
[{"remarks": "Netherlands", "meta": {"serverDescription": "10 Gbit/s"},
  "outbounds": [{"protocol": "vless", "tag": "proxy",
    "settings": {"vnext": [{"address": "nl.example", "port": 443,
      "users": [{"id": "u"}]}]}}]}]''';
      final loc = parseSubscriptionBody(xray).locations.single;
      expect(loc.description, '10 Gbit/s');
      expect(loc.subtitle, '10 Gbit/s');

      const singbox = '''
{"outbounds": [{"tag": "NL", "type": "vless", "server": "nl.example",
  "server_port": 443, "uuid": "u", "meta": {"serverDescription": "for gaming"}}]}''';
      expect(
        parseSubscriptionBody(singbox).locations.single.description,
        'for gaming',
      );
    });

    test('an undecodable description costs the description, not the name', () {
      const link =
          'vless://u@de.example:443?security=none#Germany?serverDescription=%%%';
      final loc = parseShareLink(link).location!;
      expect(loc.label, 'Germany');
    });
  });

  group('what the row says a server is', () {
    Location loc(Map<String, dynamic> proxy, {String description = ''}) =>
        Location(id: 'x', label: 'X', proxy: proxy, description: description);

    test('protocol, transport and what protects it — in that order', () {
      expect(
        loc({
          'type': 'vless',
          'server': 'de.example',
          'network': 'xhttp',
          'reality-opts': {'public-key': 'k'},
        }).subtitle,
        'VLESS · XHTTP · Reality',
      );
      expect(
        loc({
          'type': 'vmess',
          'server': 'de.example',
          'network': 'grpc',
          'tls': true,
        }).subtitle,
        'VMess · gRPC · TLS',
      );
    });

    test('plain tcp is written, because a gap would read as "not checked"', () {
      expect(
        loc({
          'type': 'vless',
          'server': 'de.example',
          'network': 'tcp',
          'tls': true,
        }).subtitle,
        'VLESS · TCP · TLS',
      );
      expect(
        loc({'type': 'vless', 'server': 'de.example', 'tls': true}).subtitle,
        'VLESS · TCP · TLS',
      );
    });

    test('a protocol whose transport is not a choice still names it', () {
      expect(
        loc({'type': 'hysteria2', 'server': 'de.example'}).subtitle,
        'Hysteria2 · QUIC · TLS',
      );
    });

    test('nothing protecting the connection is said out loud', () {
      expect(
        loc({'type': 'vless', 'server': 'de.example'}).subtitle,
        'VLESS · TCP · No TLS',
      );
    });

    test(
      'httpupgrade is named as itself, not as the websocket it is stored as',
      () {
        final proxy = {
          'type': 'vless',
          'server': 'de.example',
          'network': 'ws',
          'ws-opts': {'path': '/', 'v2ray-http-upgrade': true},
        };
        expect(
          loc(proxy).transport,
          'HTTPUpgrade',
          reason:
              'calling it WS would name a transport the server is not set up for',
        );
        expect(
          loc({
            'type': 'vless',
            'server': 'de.example',
            'network': 'ws',
          }).transport,
          'WS',
        );
      },
    );

    test('a provider description replaces the line, all of it', () {
      expect(
        loc({
          'type': 'vless',
          'server': 'de.example',
          'network': 'xhttp',
        }, description: 'до 10 Гбит/с').subtitle,
        'до 10 Гбит/с',
      );
    });

    test('the address is nowhere in it', () {
      final row = loc({
        'type': 'vless',
        'server': 'secret.example',
        'network': 'ws',
      });
      expect(row.subtitle, isNot(contains('secret.example')));
    });
  });
}
