import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:anoya/core/app_version.dart';
import 'package:anoya/core/device_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> loadBuild(String build) async {
    PackageInfo.setMockInitialValues(
      appName: kAppName,
      packageName: 'org.example.anoya',
      version: '2.3.4',
      buildNumber: build,
      buildSignature: '',
    );
    await loadAppVersion();
  }

  setUp(() => loadBuild('57'));

  test('uses the installed version even for a build override', () {
    expect(appVersion, '2.3.4');
    expect(appBuild, '57');
    expect(DeviceIdentity.userAgent, 'Anoya/2.3.4');
    expect(appVersionLabel, '2.3.4 (57)');
  });

  test('a missing build number leaves the version usable', () async {
    await loadBuild('');
    expect(appVersionLabel, '2.3.4');
    expect(DeviceIdentity.userAgent, 'Anoya/2.3.4');
  });

  test('the engine pin matches go.mod', () {
    final gomod = File('native/mihomocore/go.mod').readAsStringSync();
    final m = RegExp(r'github\.com/metacubex/mihomo (\S+)').firstMatch(gomod);
    expect(m, isNotNull);
    expect(
      kEnginePin,
      m!.group(1),
      reason:
          'the About section would otherwise name an engine we do not build',
    );
  });

  test('the app name matches the bundle it ships as', () {
    final xcconfig = File(
      'macos/Runner/Configs/AppInfo.xcconfig',
    ).readAsStringSync();
    final m = RegExp(
      r'^PRODUCT_NAME\s*=\s*(\S+)\s*$',
      multiLine: true,
    ).firstMatch(xcconfig);
    expect(m, isNotNull);
    expect(kAppName, m!.group(1));
  });

  test('the User-Agent is the name and that version', () {
    expect(DeviceIdentity.userAgent, '$kAppName/$appVersion');
    expect(DeviceIdentity.userAgent, matches(RegExp(r'^[\x21-\x7E]+$')));
  });

  group('what the About section reads out', () {
    test('a release tag reads as a plain version', () {
      expect(engineVersionLabel, 'mihomo 1.19.33');
    });

    test('the app line pairs version and build, the way Apple shows it', () {
      expect(appVersionLabel, '$appVersion ($appBuild)');
    });
  });
}
