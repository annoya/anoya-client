import 'package:uuid/uuid.dart';

import '../../l10n/l10n.dart';
import '../app_error.dart';
import '../log.dart';
import '../norm_config.dart';
import '../profiles/profile.dart';
import '../profiles/profile_store.dart';
import 'agw_ffi.dart';
import 'amnezia_account.dart';
import 'amnezia_errors.dart';
import 'gateway.dart';
import 'secondary_config.dart';
import 'vpn_key.dart';
import 'wg_keys.dart';

final class AmneziaSource {
  AmneziaSource(this.profile, {AmneziaGateway? gateway}) : _injected = gateway;

  final Profile profile;
  final AmneziaGateway? _injected;

  AmneziaState get _state =>
      profile.amnezia ??
      const AmneziaState(
        serviceType: '',
        serviceProtocol: '',
        userCountryCode: '',
      );

  Future<AmneziaGateway> _gateway() async =>
      _injected ??
      AmneziaGateway(installationUuid: await ProfileStore.amneziaInstallId());

  Future<String> _key() async {
    final key = await ProfileStore.amneziaKey(profile.id);
    if (key != null && key.isNotEmpty) return key;
    Log.e('amnezia: no stored key for ${profile.id}');
    throw AppErrorException(
      AppError(
        L10n.current.amneziaErrorLostKeyTitle,
        detail: L10n.current.amneziaErrorLostKeyDetail,
      ),
    );
  }

  AppErrorException _refused(String request, AgwResponse res) {
    Log.e(
      'amnezia: $request failed',
      res.code == AgwStatus.ok
          ? 'http ${res.httpStatus}'
                '${res.message.isEmpty ? '' : ' "${res.message}"'}'
          : '${AgwStatus.describe(res.code)} (agw ${res.code})',
    );
    return AppErrorException(describeAmneziaError(res));
  }

  Future<Profile> refresh() async {
    final key = await _key();
    final gw = await _gateway();
    final res = await gw.accountInfo(
      apiKey: key,
      serviceType: _state.serviceType,
      userCountryCode: _state.userCountryCode,
      subscriptionStatus: _state.account.expired ? 'expired' : 'active',
    );
    if (!res.ok) throw _refused('account_info', res);

    final account = AmneziaAccount.fromJson(res.json);
    final next = _state.copyWith(account: account);
    final resolved = {
      for (final l in profile.locations)
        if (l.proxy.isNotEmpty) l.id: l,
    };
    final locations = [
      for (final l in amneziaLocations(next))
        if (resolved[l.id] case final r?)
          Location(
            id: r.id,
            label: r.label,
            proxy: r.proxy,
            description: r.description,
            countryCode: l.countryCode,
          )
        else
          l,
    ];
    return profile.copyWith(
      locations: locations,
      amnezia: next,
      refreshedAt: DateTime.now(),
    );
  }

  Future<Profile> resolveSelection(
    String selectionId, {
    bool force = false,
  }) async {
    final parts = amneziaLocationParts(selectionId);
    if (parts == null) return profile;
    if (!force && isFresh(selectionId)) return profile;

    final request = (profile.id, selectionId);
    final response = await _issuing.putIfAbsent(
      request,
      () => _issue(selectionId, parts).whenComplete(() {
        _issuing.remove(request);
      }),
    );
    return _withServer(selectionId, response);
  }

  static final _issuing = <(String, String), Future<AmneziaSecondaryConfig>>{};

  Future<AmneziaSecondaryConfig> _issue(
    String selectionId,
    ({String country, String protocol}) parts,
  ) async {
    final key = await _key();
    final protocol = parts.protocol.isEmpty
        ? _state.serviceProtocol
        : parts.protocol;
    final wg = protocol == 'awg' ? await generateWgKeyPair() : null;
    final publicKey = wg?.publicKey ?? const Uuid().v4();

    final gw = await _gateway();
    final res = await gw.config(
      apiKey: key,
      serviceType: _state.serviceType,
      serviceProtocol: protocol,
      userCountryCode: _state.userCountryCode,
      publicKey: publicKey,
      serverCountryCode: parts.country,
      isConnectEvent: true,
    );
    if (!res.ok) {
      throw _refused(
        'config for ${parts.country.isEmpty ? 'the free service' : parts.country}'
        ' (${amneziaProtocolLabel(protocol)})',
        res,
      );
    }

    final label = _labelFor(selectionId);
    final parsed = parseAmneziaSecondaryConfig(
      res.json,
      label: label,
      privateKey: wg?.privateKey ?? '',
    );
    if (parsed == null) {
      Log.e('amnezia: config for ${parts.country} has no usable server');
      throw AppErrorException(kAmneziaEmptyAnswer);
    }

    Log.i(
      'amnezia: issued ${amneziaProtocolLabel(protocol)} config for '
      '${parts.country.isEmpty ? 'the free service' : parts.country}'
      '${parsed.routing == null ? '' : ', routing ${parsed.routing!.mode}, ${parsed.routing!.rules.fold(0, (n, r) => n + r.values.length)} entries'}',
    );

    return parsed;
  }

  Profile _withServer(String selectionId, AmneziaSecondaryConfig parsed) {
    return profile.copyWith(
      locations: [
        for (final l in profile.locations)
          if (l.id == selectionId)
            Location(
              id: l.id,
              label: l.label,
              proxy: parsed.location.proxy,
              description: l.description,
              countryCode: l.countryCode,
            )
          else if (l.isPlaceholder)
            l
          else
            Location(
              id: l.id,
              label: l.label,
              proxy: const {},
              description: l.description,
              countryCode: l.countryCode,
            ),
      ],
      dns: parsed.dns,
      providerRouting: (value: parsed.routing),
      amnezia: _state.copyWith(
        expiries: {
          if (parsed.expiresAt != null) selectionId: parsed.expiresAt!,
        },
      ),
    );
  }

  bool isFresh(String selectionId) {
    final current = profile.locations
        .where((l) => l.id == selectionId && !l.isPlaceholder)
        .firstOrNull;
    if (current == null) return false;
    final expiry = _state.expiries[selectionId];
    if (expiry == null) return true;
    return DateTime.now().toUtc().isBefore(
      expiry.subtract(kAmneziaExpiryMargin),
    );
  }

  String _labelFor(String id) {
    for (final l in profile.locations) {
      if (l.id == id) return l.label;
    }
    return profile.name;
  }

  Future<void> dispose() => ProfileStore.deleteAmneziaKey(profile.id);
}

const kAmneziaExpiryMargin = Duration(minutes: 5);

String? amneziaKeyUnsupported(AmneziaVpnKey key) {
  if (key.serviceType == 'amnezia-free') {
    return L10n.current.amneziaErrorFreeTierUnsupported;
  }
  return null;
}

Profile amneziaProfileFor(AmneziaVpnKey key, {required String id}) => Profile(
  id: id,
  type: ProfileType.amnezia,
  name: key.name.isEmpty ? L10n.current.configKindSubscriptionPlain : key.name,
  locations: const [],
  amnezia: AmneziaState(
    serviceType: key.serviceType,
    serviceProtocol: key.serviceProtocol,
    userCountryCode: key.userCountryCode,
  ),
);
