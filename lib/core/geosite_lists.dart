import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'geo_store.dart';
import 'geosite_index.dart';
import 'log.dart';
import 'vpn/network_extension_core.dart';
import 'norm_config.dart';

class GeositeFiles {
  const GeositeFiles({this.domains, this.classical});

  final String? domains;

  final String? classical;
}

class GeositeEntries {
  const GeositeEntries({
    this.domains = const [],
    this.classical = const [],
    this.skipped = 0,
  });

  final List<String> domains;

  final List<String> classical;

  final int skipped;

  bool get isEmpty => domains.isEmpty && classical.isEmpty;
}

class GeositeLists {
  // Inside the engine's home dir so mihomo's `IsSafePath` accepts it.
  static const dirName = 'geosite';
  static const _manifestFile = 'manifest.json';

  static String baseName(String value) {
    final v = value.trim().toLowerCase();
    return v.startsWith('!') ? v.substring(1) : v;
  }

  static Future<Map<String, GeositeFiles>> prepare(
    Iterable<String> values,
  ) async {
    final names = {
      for (final v in values)
        if (RoutingRule.isValidValue('geosite', baseName(v))) baseName(v),
    };
    if (names.isEmpty) return const {};
    try {
      final shared = await NetworkExtensionCore.sharedDir();
      if (shared == null) return const {};
      final dat = File('$shared/${GeoStore.geositeFile}');
      if (!await dat.exists()) return const {};
      final stat = await dat.stat();
      final key = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
      final dir = Directory('$shared/$dirName');
      if (!await dir.exists()) await dir.create(recursive: true);

      final manifest = File('${dir.path}/$_manifestFile');
      final saved = await _readManifest(manifest);
      final fresh = saved?.key == key;
      final counts = fresh ? saved!.counts : <String, (int, int)>{};

      final missing = {
        for (final n in names)
          if (!counts.containsKey(n) ||
              !await _filesPresent(dir, n, counts[n]!))
            n,
      };
      if (missing.isNotEmpty) {
        final sw = Stopwatch()..start();
        final path = dat.path;
        final compiled = await Isolate.run(
          () => extract(File(path).readAsBytesSync(), missing),
        );
        for (final n in missing) {
          final e = compiled[n] ?? const GeositeEntries();
          await _write(File(_domainsPath(dir, n)), e.domains);
          await _write(File(_classicalPath(dir, n)), e.classical);
          counts[n] = (e.domains.length, e.classical.length);
          if (e.isEmpty) {
            Log.e('geosite: nothing to match', n);
          } else if (e.skipped > 0) {
            Log.e('geosite: entries skipped', '$n: ${e.skipped}');
          }
        }
        if (!fresh) await _dropOthers(dir, counts.keys.toSet());
        await _writeManifest(manifest, key, counts);
        Log.i(
          'geosite: compiled ${missing.length} '
          'categor${missing.length == 1 ? 'y' : 'ies'} '
          'in ${sw.elapsedMilliseconds} ms',
        );
      }

      return {
        for (final n in names)
          if (counts[n] case (final d, final c) when d > 0 || c > 0)
            n: GeositeFiles(
              domains: d > 0 ? _domainsPath(dir, n) : null,
              classical: c > 0 ? _classicalPath(dir, n) : null,
            ),
      };
    } catch (e) {
      Log.e('geosite: compile failed', '$e');
      return const {};
    }
  }

  static Map<String, GeositeEntries> extract(Uint8List dat, Set<String> names) {
    final wanted = {for (final n in names) n.split('@').first};
    final found = <String, List<_Domain>>{};
    final r = GeoProtoReader(dat);
    while (!r.done) {
      final tag = r.varint();
      if (tag >> 3 == 1 && tag & 7 == 2) {
        final entry = r.slice(r.varint());
        final (name, domains) = _entry(entry, wanted);
        if (domains != null) found[name] = domains;
      } else {
        r.skip(tag);
      }
    }
    return {
      for (final n in names)
        if (found[n.split('@').first] case final domains?)
          n: _entries(domains, {
            for (final a in n.split('@').skip(1))
              if (a.trim().isNotEmpty) a.trim(),
          }),
    };
  }

  static (String, List<_Domain>?) _entry(GeoProtoReader r, Set<String> wanted) {
    var name = '';
    final raw = <Uint8List>[];
    while (!r.done) {
      final tag = r.varint();
      switch (tag >> 3) {
        case 1 when tag & 7 == 2:
          name = utf8
              .decode(r.bytes(r.varint()), allowMalformed: true)
              .toLowerCase();
        case 2 when tag & 7 == 2:
          raw.add(r.bytes(r.varint()));
        default:
          r.skip(tag);
      }
    }
    if (!wanted.contains(name)) return (name, null);
    return (name, [for (final d in raw) _domain(GeoProtoReader(d))]);
  }

  static _Domain _domain(GeoProtoReader r) {
    var type = 0;
    var value = '';
    final attrs = <String>{};
    while (!r.done) {
      final tag = r.varint();
      switch (tag >> 3) {
        case 1 when tag & 7 == 0:
          type = r.varint();
        case 2 when tag & 7 == 2:
          value = utf8.decode(r.bytes(r.varint()), allowMalformed: true);
        case 3 when tag & 7 == 2:
          attrs.add(_attrKey(r.slice(r.varint())));
        default:
          r.skip(tag);
      }
    }
    return _Domain(type, value, attrs);
  }

  static String _attrKey(GeoProtoReader r) {
    var key = '';
    while (!r.done) {
      final tag = r.varint();
      if (tag >> 3 == 1 && tag & 7 == 2) {
        key = utf8.decode(r.bytes(r.varint()), allowMalformed: true);
      } else {
        r.skip(tag);
      }
    }
    return key.toLowerCase();
  }

  static final _hostRe = RegExp(r'^[a-z0-9_-][a-z0-9_.-]*$');
  static final _regexRe = RegExp(r'^[^\x00-\x1f\x7f]+$');

  static GeositeEntries _entries(List<_Domain> all, Set<String> attrs) {
    final domains = <String>[];
    final classical = <String>[];
    var skipped = 0;
    for (final d in all) {
      if (!attrs.every(d.attrs.contains)) continue;
      final host = d.value.trim().toLowerCase();
      final line = switch (d.type) {
        2 when _hostRe.hasMatch(host) => '+.$host',
        3 when _hostRe.hasMatch(host) => host,
        0 when _hostRe.hasMatch(host) => 'DOMAIN-KEYWORD,$host',
        1 when _regexRe.hasMatch(d.value.trim()) =>
          'DOMAIN-REGEX,${d.value.trim()}',
        _ => null,
      };
      if (line == null) {
        skipped++;
      } else if (d.type == 2 || d.type == 3) {
        domains.add(line);
      } else {
        classical.add(line);
      }
    }
    return GeositeEntries(
      domains: domains,
      classical: classical,
      skipped: skipped,
    );
  }

  static String _domainsPath(Directory dir, String name) =>
      '${dir.path}/gs-$name.txt';

  static String _classicalPath(Directory dir, String name) =>
      '${dir.path}/gs-$name.classical.txt';

  static Future<bool> _filesPresent(
    Directory dir,
    String name,
    (int, int) counts,
  ) async =>
      (counts.$1 == 0 || await File(_domainsPath(dir, name)).exists()) &&
      (counts.$2 == 0 || await File(_classicalPath(dir, name)).exists());

  static Future<void> _write(File f, List<String> lines) async {
    if (lines.isEmpty) {
      if (await f.exists()) await f.delete();
      return;
    }
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString('${lines.join('\n')}\n', flush: true);
    await tmp.rename(f.path);
  }

  static Future<void> _dropOthers(Directory dir, Set<String> keep) async {
    final wanted = {
      _manifestFile,
      for (final n in keep) ...[
        p.basename(_domainsPath(dir, n)),
        p.basename(_classicalPath(dir, n)),
      ],
    };
    await for (final e in dir.list()) {
      if (e is! File || wanted.contains(p.basename(e.path))) continue;
      try {
        await e.delete();
      } catch (err) {
        Log.e('geosite: stale list not removed', '$err');
      }
    }
  }

  static Future<({String key, Map<String, (int, int)> counts})?> _readManifest(
    File f,
  ) async {
    try {
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return (
        key: j['dat_key'] as String,
        counts: {
          for (final e in (j['lists'] as Map<String, dynamic>).entries)
            e.key: ((e.value as List)[0] as int, (e.value as List)[1] as int),
        },
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeManifest(
    File f,
    String key,
    Map<String, (int, int)> counts,
  ) async {
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'dat_key': key,
        'lists': {
          for (final e in counts.entries) e.key: [e.value.$1, e.value.$2],
        },
      }),
      flush: true,
    );
    await tmp.rename(f.path);
  }
}

class _Domain {
  const _Domain(this.type, this.value, this.attrs);

  final int type;
  final String value;
  final Set<String> attrs;
}
