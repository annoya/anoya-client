# Architecture Decision Records

One record per feature, not per micro-decision: everything decided while
building a thing belongs in that thing's ADR, including the options that were
tried and dropped.

Records are numbered in one sequence shared with the server side. The
service-only records (007, 011, 013) live in the
[anoya-web-panel](https://github.com/anoya/anoya-web-panel) repository; the
ones marked `both` are decisions about the boundary between the two products,
so they are
kept in both repositories and must be edited in both. The **Product** column is
how you filter.

Read the ADR for a subsystem before changing it. The **Alternatives Considered**
section is the point of the document — it is what keeps a settled question from
being reopened with the same wrong answer. The **Invariants** section is what a
test protects: if one of those tests fails, revisit the decision rather than the
test.

## Records

| # | Product | Decision | Covers |
|---|---|---|---|
| [001](ADR-001-system-tunnel-via-network-extension.md) | client | Tunnel as a Network Extension, engine linked in | why not a local proxy, App Group, entitlements, gVisor, TCC |
| [002](ADR-002-seamless-switching-without-leaks.md) | client | Switching by engine reload; nothing excluded from the tunnel | reload-only path, engine dials outside the tunnel without excluded routes, ICMP forwarding, connection redial, leak evidence |
| [003](ADR-003-split-tunneling-model.md) | both | Split tunneling as rule sets, opt-in per configuration | managed vs local policy, LAN switch, geo databases, platform-gated rule types |
| [004](ADR-004-on-demand-and-the-kill-switch.md) | client | On-demand auto-connect; no kill switch | intent/paused/systemArmed, persisted config, why `includeAllNetworks` was rejected |
| [005](ADR-005-multi-configuration-client.md) | client | Three domains of authority: self-hosted, subscription, link | why not one backend, capability degradation, `ConfigSource`, refetch policy |
| [006](ADR-006-authentication-passwords-and-oidc.md) | both | Passwords plus generic OIDC, client-direct with PKCE | why not server-mediated, JIT provisioning, allowlists |
| [008](ADR-008-dns-rides-the-config.md) | both | DNS resolvers ride the config; the OS-level DNS setting is a decoy | dns-hijack + fake-ip, per-source resolvers, Cloudflare DoH fallback, sanitation, bootstrap, `Bundle.DNS` |
| [009](ADR-009-amnezia-subscriptions.md) | client | Key subscriptions as a fourth domain, with the gateway transport borrowed | `vpn://` codec, servers issued on demand, location × protocol, libagw, why no provider is named in the UI |
| [010](ADR-010-connection-check.md) | client | The app verifies the tunnel carries traffic, and never drops it over the answer | passive byte counters first, mihomo `URLTest` second, handshake warm-up, why not `external-controller` |
| [012](ADR-012-app-shell-per-platform.md) | client | The window closes to the menu bar or tray; the tunnel outlives the app | macOS menu bar split, Windows and Linux tray, one running copy, window size, Android notification ask, log caps, Linux purge, APK naming |
| [014](ADR-014-silent-tunnel-recovery.md) | client | A silent tunnel is healed by reloading the engine on its own config | the engine watchdog, a probe that confirms the silence, the pause while asleep or offline, why not reload on `wake()`, stop/start or a reconnect |
| [015](ADR-015-qr-import-on-phones.md) | client | QR codes are scanned on phones only, with zxing-cpp, into the link field | why not ML Kit, no desktop camera, key-series framing, deep-link unwrapping, no auto-add |
| [016](ADR-016-extension-logs-in-the-app-group.md) | client | The tunnel's logs live in the App Group, readable with the tunnel down | supersedes ADR-001's logging invariant, profiles naming the group, truncate-not-unlink, rotation on read |
| [017](ADR-017-linux-secrets-fallback.md) | client | On Linux without a keyring, secrets fall back to a 0600 file | why not systemd-creds or the root service, serialized writes, keyring takes over again |
| [018](ADR-018-rule-set-import-export.md) | client | Rule sets export in our format only; Clash, Shadowrocket/Surge and Happ are migrated in | file and anoya:// link, preview with what was dropped, always a new set, one QR or none |
| [019](ADR-019-rules-hold-lists-of-values.md) | client | A rule holds a list of values; long lists reach the engine as inline rule sets | pasted lists and how they are tidied, domain/address companions, multi-select geo, why not bulk-add |
| [020](ADR-020-icloud-sync.md) | client | Configurations and settings sync through iCloud, sealed with a key from iCloud Keychain | opt-in per device, key-value store, recipes instead of profiles, what stays per device, three-way merge, why not CloudKit |
| [021](ADR-021-ios-tunnel-memory-budget.md) | client | The iOS tunnel holds itself under the jetsam cap instead of being killed at it | low-memory build, Go soft limit, release on pressure with a memory breakdown, shedding near the cap, why not restart or session caps |
| [022](ADR-022-android-per-app-split.md) | client | Android splits by app: rules in the engine, a device list in the system | supersedes ADR-003's process-name gating, package lookup through getConnectionOwnerUid, app picker, apps outside the VPN, why not exclusions as rules |
| [023](ADR-023-configurations-in-the-keychain.md) | client | Configurations live in the platform keychain, with their keys | one secure document, first-unlock accessibility, never saving over an unreadable store, Linux fallback, why not plain JSON or an encrypted file |
| [024](ADR-024-tunnel-notifications.md) | client | The tunnel notifies when it cannot help, from its own process | silence after a reload, a start without the app that failed, one per episode, words from the app, Android channel and icon, why not the connection check |
| [025](ADR-025-device-transfer-and-android-tv.md) | client | A phone carries the setup to a TV or computer over the local network; Android TV runs the same app | receive code, X25519 + AES-GCM over LAN HTTP, recipes as in iCloud sync, confirm before adding, leanback manifest, overscan, two-column home, D-pad focus, why not a relay or Drive |
| [026](ADR-026-subscription-rules.md) | client | A Clash subscription with rules runs by its own rules or as a server list | two modes, config passed through filtered, proxy groups on Home, choices only within a select, lists after consent and after connect, rendering before the plain address, why not translation or services with a main server |
| [027](ADR-027-other-vpns-on-the-desktop.md) | client | On the desktop, DNS protection is the user's choice and off by default; an Amnezia config's routing is server routing | `strict-route` switch in Advanced, why ADR-008's leak argument was not enough, `allowed_ips` and Xray `routing` as provider routing, private-subnet rules before LAN direct, why not corporate exceptions or `route-address` first |
| [028](ADR-028-corporate-domains.md) | both | Corporate domains are a device setting resolved at the company's DNS, with real addresses, outside the VPN | `nameserver-policy` + `fake-ip-filter` + a direct rule per entry, why not a rule set, `direct-nameserver`, `system` or route exclusion, what another VPN's adapter still blocks |
| [029](ADR-029-local-dns.md) | both | A local DNS answers the names direct rules send past the VPN, with real addresses | Settings › DNS screen, `nameserver-policy` + `fake-ip-filter` from direct domain rules + `direct-nameserver`, why not `direct-nameserver` alone, fake-ip off or per-configuration |
| [030](ADR-030-import-link.md) | client | A subscription is offered to the app through `anoya://install-config?url=`, into the link field | panels' "add to app" buttons, the launch action on every platform, scheme registration per platform, why not add at once or `app_links` |
| [031](ADR-031-android-quick-settings-tile.md) | client | A Quick Settings tile connects and disconnects on Android, from the tunnel's process | tile state and subtitle, start from the saved config, when the app opens instead, why not the app's process or a re-render |

## Open Questions

[OPEN-QUESTIONS.md](OPEN-QUESTIONS.md) holds the decisions that are *not* made
yet — the ones the code reviews surfaced and left to a product, deployment or
timing call. It is the complement of the records above: an entry leaves that
file by becoming an ADR, not by being quietly implemented.

## Writing a New One

Copy the shape of an existing record:

```
# ADR-NNN: <what was decided, as a sentence>

## Status        Accepted / Superseded by ADR-NNN
## Date
## Context       what made this non-obvious
## Decision      what we do now, whole feature
## Invariants    what must never break, and what test pins it
## Alternatives Considered   each with "Rejected because…"
## Evidence      only when settled by measurement — with the numbers
## Consequences  costs, ruled-out options, known gaps
## Where It Lives   code and test paths
```

Superseding is normal: give the old record `Superseded by ADR-NNN` and leave it
in place. The history of a decision is often the most useful part — it shows
which cheap-looking alternative was already tried.
