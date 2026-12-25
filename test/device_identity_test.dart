import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:anoya/core/device_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('vpn-device');
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmp.path,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/device_info'),
      (call) async => {
        'computerName': 'private',
        'hostName': 'private.local',
        'arch': 'arm64',
        'model': 'Mac14,2',
        'modelName': 'MacBook Air',
        'kernelVersion': '',
        'osRelease': '',
        'majorVersion': 15,
        'minorVersion': 1,
        'patchVersion': 0,
        'activeCPUs': 8,
        'memorySize': 0,
        'cpuFrequency': 0,
        'systemGUID': 'private-guid',
      },
    );
    DeviceIdentityStore.debugCache(null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/device_info'),
      null,
    );
    tmp.deleteSync(recursive: true);
    DeviceIdentityStore.debugCache(null);
  });

  test('the id satisfies what panels accept', () async {
    final id = await DeviceIdentityStore.load();
    expect(id.hwid.length, inInclusiveRange(10, 64));
    expect(
      id.hwid,
      matches(RegExp(r'^[A-Za-z0-9=-]+$')),
      reason: 'the convention allows only these characters',
    );
  });

  test(
    'the id survives a restart, so a launch does not cost a device slot',
    () async {
      final first = (await DeviceIdentityStore.load()).hwid;
      DeviceIdentityStore.debugCache(null);
      expect((await DeviceIdentityStore.load()).hwid, first);
    },
  );

  test('a damaged stored id is replaced rather than sent as-is', () async {
    File(
      '${tmp.path}/device.json',
    ).writeAsStringSync(jsonEncode({'hwid': 'oops!'}));
    final id = await DeviceIdentityStore.load();
    expect(id.hwid, isNot('oops!'));
    expect(id.hwid, matches(RegExp(r'^[A-Za-z0-9=-]+$')));
  });

  test(
    'headers carry the id always and the device detail when known',
    () async {
      final id = await DeviceIdentityStore.load();
      expect(id.headers['x-hwid'], id.hwid);
      expect(id.headers['user-agent'], DeviceIdentity.userAgent);
      expect(id.headers['x-device-os'], 'macOS');
      expect(id.headers['x-ver-os'], '15.1');
      expect(id.headers['x-device-model'], 'Mac14,2');
      expect(id.label, 'Mac14,2 · macOS 15.1');
      expect(id.headers.toString(), isNot(contains('private')));
    },
    skip: Platform.isLinux || Platform.isWindows
        ? 'desktop builds describe the device without the platform channel'
        : false,
  );

  test('an unknown device still yields a usable identity', () async {
    DeviceIdentityStore.debugCache(
      const DeviceIdentity(
        hwid: 'abcdef0123',
        os: '',
        osVersion: '',
        model: '',
      ),
    );
    final id = await DeviceIdentityStore.load();
    expect(
      id.headers.keys,
      ['user-agent', 'x-hwid'],
      reason:
          'the app names itself even when it knows nothing about the device',
    );
    expect(id.label, 'This device');
  });
}
