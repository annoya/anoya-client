library;

import 'package:package_info_plus/package_info_plus.dart';

import 'log.dart';

const kAppName = 'Anoya';

String _version = '';
String _build = '';

String get appVersion => _version;

String get appBuild => _build;

Future<void> loadAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    _version = info.version;
    _build = info.buildNumber;
  } catch (e) {
    Log.e('app version', e);
  }
}

const kEnginePin = 'v1.19.33';

String get engineVersionLabel {
  final parts = kEnginePin.split('-');
  final version = parts.first.replaceFirst('v', '');
  return parts.length >= 3
      ? 'mihomo $version-${parts.last}'
      : 'mihomo $version';
}

String get appVersionLabel => _version.isEmpty
    ? 'unknown'
    : _build.isEmpty
    ? _version
    : '$_version ($_build)';

const kTermsUrl = 'https://anoya.io/terms';
const kPrivacyUrl = 'https://anoya.io/privacy';
