# ADR-008: DNS resolvers ride the VPN config; the OS-level DNS setting is a decoy

## Status

Accepted; the `strict-route` part is replaced by ADR-027 (opt-in, off by default)

## Date

2026-08-09

## Context

Apple's NetworkExtension takes the tunnel's DNS servers as part of
`setTunnelNetworkSettings`, which is installed once at start and must never be
re-applied on a live session (ADR-002: the teardown between old and new
settings is a real leak window). Read literally, that makes DNS immutable for
the life of the tunnel — the opposite of what per-config DNS needs, and the
reason this was non-obvious.

The engine dissolves the problem. mihomo's TUN inbound hijacks every packet to
port 53 (`dns-hijack: any:53`) regardless of destination address, answers from
its own resolver in fake-ip mode, and rebuilds that resolver from the `dns:`
block on every config application (`executor.ApplyConfig → updateDNS`,
carrying the fake-ip mapping cache over via `PatchFrom`). Since a config
switch is already a hot reload of the engine (ADR-002), whatever the `dns:`
block says changes with the config — no NE settings involved.

The remaining questions were where per-config DNS values can come from at all,
and how much of a foreign `dns:` block to trust. The client has three config
domains (ADR-005): the self-hosted bundle (JSON we define), subscriptions
(base64 link lists, which cannot carry DNS, or Clash/mihomo YAML, Xray JSON and
sing-box JSON, which can), and bare share links (cannot carry DNS by format).

## Decision

**The OS-level DNS setting is a constant decoy.** `NEDNSSettings` stays at
`1.1.1.1, 8.8.8.8` with `matchDomains = [""]`; its only job is to make the OS
send DNS queries as packets into the tunnel, where the `any:53` hijack takes
them. Those addresses never receive a query.

**On Android the decoy is `172.19.0.2`, the other host of the tunnel's own /30,
never a public resolver.** With `1.1.1.1` there, Private DNS in its default
"automatic" mode found the address speaks DNS-over-TLS, moved every lookup to
port 853 past the hijack, and in split mode no domain rule matched again. The
renderer rejects all traffic to the decoy ahead of every rule
(`IP-CIDR,172.19.0.2/32,REJECT`), so the DoT probe fails and Android stays on
plain DNS. Apple gets no such rule: its system resolver never upgrades.

**Sniffing is on everywhere** (TLS, HTTP, QUIC). Chrome's own DoH, and Private
DNS where it still wins, hand apps real addresses; the connection arrives as a
bare IP and every domain rule silently matches nothing. The sniffer reads the
name back out of the handshake for rule matching and leaves the destination as
the app chose: re-resolving it would send a direct connection's lookup through
the resolvers above.

**Where the engine owns the device (Windows, Linux), the tun runs with
`strict-route`.** Windows asks every adapter's resolver in parallel, and the copy
sent to the ISP never enters the tun, so no rule can catch it; only the WFP
filters sing-tun installs for `strict-route` block it. Pinned by
`test/mihomo_tun_config_test.dart` (*closes the DNS side door Windows opens on
every other adapter*).

**The real resolvers live in the engine config and travel with it.** The
config's DNS enters the pipeline at its source — the self-hosted bundle's
`dns` field (`anoya-web-panel/shared/normconfig`), a subscription's resolver list
(Clash `dns.nameserver`, Xray and sing-box `dns.servers`), nothing for a link
list or a bare link — is persisted on the `Profile`,
carried through `NormConfig`, and rendered into the `dns:` block of the engine
YAML. Switching configs switches DNS through the same hot reload as everything
else. A refresh replaces the whole list, so a source that drops its DNS drops
ours too.

**No DNS in the config means the app's default, and the default is the user's
to change.** It ships as `https://1.1.1.1/dns-query` and is settable in
Settings — a preset or a typed address, held to the renderer's standard plus
one it cannot enforce: a resolver named by domain would need resolving before
it could resolve anything, so the default must be addressed by IP. This is not
a fourth source arguing with the three: it applies only where none of them made
a choice, and a default nobody chose is exactly what a user may change.

**The default rides the tunnel; reaching the proxy does not, and gets company.**
Pinned, the query says nothing to the local network and reaches the resolver
from the exit's address rather than the user's — and a network that blocks that
resolver, which is a plausible reason to be running a VPN, stops mattering.
The unpinned `proxy-server-nameserver` behind it carries three operators rather
than one, because it resolves a single hostname the local network already
watched the device dial: redundancy is nearly free there and expensive in the
query list, where mihomo asks every entry at once and each extra one is another
company reading every domain. A configuration that named its own resolver gets
no additions — handing its provider's hostname to parties it never chose is not
ours to do.

**Only the resolvers are adopted, never the whole foreign `dns:` block.**
`enhanced-mode: fake-ip` and `fake-ip-range: 198.18.0.1/16` are app constants:
the OS caches the fake addresses the engine handed out, so a range that moved
with the config would strand every cached answer on a hot switch.

**The fake-address map outlives the engine, and a new engine waits for it.**
`store-fake-ip` keeps the map in `cache.db` in the engine's home, so apps
holding cached fake addresses keep working across a restart. The file is a
bbolt database under a file lock, and mihomo gives up on it after one second
and then runs the whole session with a store that neither records nor finds
anything: every connection by fake address is dialled as a literal
`198.18.x.x` and times out, and only traffic whose SNI the sniffer reads gets
through. On iOS that happens when the system stops the tunnel and on-demand
starts a new extension process before the old one has let go of the file. So
the engine closes the file when it stops, and before applying a config it
reopens a file mihomo could not open, waiting up to ten seconds.

**Unusable entries are dropped, never escaped.** Nameserver strings from a
subscription are attacker-supplied text headed into an engine config we
assemble as text. Anything that could not be a nameserver — whitespace,
quotes, backslashes, non-ASCII — is discarded with a log line, the same stance
ADR-003 takes for routing rule values. If everything is dropped, the fallback
applies.

**Hostname-addressed resolvers get a plain-IP bootstrap.** A config naming its
resolver by domain (`https://dns.google/dns-query`) would need DNS to set up
DNS; the renderer detects the case and adds `default-nameserver: [1.1.1.1]`.

**The proxy's own hostname is always resolvable without the proxy.** The
renderer always emits `proxy-server-nameserver` — the same resolvers, with any
`#pin` removed. This is what mihomo uses to resolve a proxy's server address;
without the block it falls back to the main resolver
(`hub/executor/executor.go`), so a subscription pinning its resolver to the
tunnel deadlocks the whole engine. `default-nameserver` does not cover this:
the engine uses it only to resolve a *nameserver's* own hostname
(`dns/resolver.go`, where it is handed to the nameserver clients and nowhere
else).

**Every format's DNS block is read, and the routing intent is translated.**
Clash already speaks mihomo's syntax and passes through as written. The two
JSON formats do not: sing-box names an outbound tag in `detour`, Xray marks a
scheme `+local`, and neither vocabulary survives into our config. Both reduce
to one question — is this query issued here, or sent out through the proxy? —
and we render exactly one outbound to answer it with. Reading a non-local
resolver as local would quietly undo the thing a DNS block is usually there to
do. Entries naming a *mechanism* (`local`, `fakeip`, `rcode://`, `dhcp://`) are
dropped rather than translated: mihomo accepts them as `udp://<word>` and they
then never answer, and `local` in particular is the tunnel's own DNS setting
inside the extension, so asking it loops back to the engine that asked.

**A `#pin` is honoured only when it names an outbound we render.** mihomo
parses the fragment as a proxy name and, failing to find one, binds the DNS
socket to a network *interface* of that name (`tunnel/dns_dialer.go`). A
provider's own group names do not survive into our config — we render `PROXY`,
`group` and `p0…pN` — so an unrecognised pin is stripped and logged, and the
resolver is kept. Only the address is held to the sanitation standard above:
pins are decoration ("🇷🇺 Direct") and judging the whole string would throw
away a good resolver over its label, silently replacing the provider's DNS
with ours.

**A resolver the tunnel cannot carry is replaced, not left to fail.** mihomo's
`udp` is off unless a proxy says otherwise, and a datagram dial through an
outbound without it is an error on every attempt — so a plain `udp://` or
`quic://` resolver pinned to such a tunnel means no DNS at all. The entry is
dropped and the encrypted fallback stands in. Unpinning it instead would be
the worse trade: a plaintext query on the local network exposes every domain
the user visits, which is what the pin was there to prevent.

**A scheme the engine does not know is dropped before it reaches the engine.**
`config.Parse` answers an unknown scheme with an error for the *whole*
document, so one `h3://` line in a subscription's DNS block would cost every
server and every rule — the tunnel simply would not start. From the JSON
formats `h3` and `h2c` are rewritten to `https` and `http` — the resolver is
kept, asked over HTTP/2, since `prefer-h3` is not set; in a Clash body, which
passes through as written, they are dropped like any other unknown scheme.
Anything else is dropped with a log line. The list is also deduplicated and
capped: the engine queries every resolver at once and takes the first answer,
so length is cost, not redundancy.

In subscription mode a DNS pin reaches its group even when no rule does.
Translate the provider's group name to the engine's positional name before
validating the pin, both in the resolver preview and in the tunnel.

## Invariants

- The `tun` section of the rendered engine config is identical across
  locations, protocols, routing policies **and DNS lists** — that section is
  the engine's condition for keeping the TUN fd (and the NE session) alive
  across a reload. The `dns` section is not part of that condition.
  Pinned by `test/hot_switch_test.dart`.
- `enhanced-mode` and `fake-ip-range` are byte-identical whatever DNS a config
  brings. Pinned by `test/mihomo_tun_config_test.dart`
  ("fake-ip settings are app constants…").
- A nameserver entry that fails sanitation never appears in the rendered YAML
  in any form. Pinned by `test/mihomo_tun_config_test.dart`
  ("unusable dns entries are dropped, never interpolated").
- An empty or fully-rejected DNS list falls back to `https://1.1.1.1/dns-query`.
  Pinned by `test/mihomo_tun_config_test.dart`.
- `proxy-server-nameserver` is always present and never carries a pin, and no
  pin survives that names an outbound the config does not define. Pinned by
  `test/mihomo_tun_config_test.dart` ("resolving the proxy never needs
  the proxy", "a pin we cannot honour is dropped, its resolver kept").
- No nameserver reaches the rendered config with a scheme `config.Parse`
  rejects, whatever format it came from. Pinned by
  `test/dns_sources_test.dart`.
- A source that says "through the proxy" comes out pinned, and one that says
  "issued here" comes out unpinned — in every format that can say either.
  Pinned by `test/dns_sources_test.dart`.
- Stopping the engine releases `cache.db`, and a start waits for a file
  another engine still holds instead of running without the fake-address map.
  Pinned by `native/mihomocore/engine/cachefile_test.go`.

## Alternatives Considered

### Re-applying NEDNSSettings on switch

Rejected. `setTunnelNetworkSettings` tears the old settings down before
installing the new ones; on a live session the OS routes fall back to the
physical interface for that window. ADR-002 exists to keep that call out of
the switching path, and DNS is not a reason to let it back in.

### Making the OS-level DNS real (no hijack, queries answered by the named servers)

Rejected. The addresses would be fixed for the tunnel's lifetime (see above),
plain UDP to third parties, and invisible to the engine's routing rules. The
hijack keeps every query inside the engine, where fake-ip needs to see it
anyway — domain-based routing works by answering DNS itself.

### Adopting the subscription's entire `dns:` block

Rejected. Fake-ip mode and range must not move between configs (cached
answers), and the block can carry listener and enhancement options we never
audited. Taking only `nameserver` keeps the trusted surface one list of
strings.

### Escaping suspicious nameserver entries instead of dropping them

Rejected. A value that needs escaping is a value we do not understand; the
YAML quoting layer protects structure, not meaning. Same reasoning as routing
rule validation (ADR-003): skip and log, never interpolate.

### A device-global DNS setting instead of per-config

Not chosen as the model: the config source is the party that knows its
resolver (a corporate resolver behind the self-hosted tunnel, a panel's DoH).
A user-facing override on top remains open — it would slot into the same
`dns` parameter of the renderer — but it is a separate feature, not this one.

## Consequences

- Resolver dials follow mihomo's defaults: direct (outside the tunnel, bound
  to the physical interface) unless the entry says otherwise. A resolver that
  must be reached *through* the tunnel is expressed in mihomo's own syntax
  (`10.0.0.53#PROXY`). This record originally claimed such an entry "passes
  the sanitizer untouched" and left it there — which was true and useless: the
  pin was honoured, the proxy's hostname then had no way to resolve, and the
  tunnel connected and carried nothing. Real subscriptions ship this (a panel
  pins `nameserver` to `#PROXY` and pairs it with its own
  `proxy-server-nameserver`, which we did not adopt). Hence the two additions
  to the Decision above.
- Every format that can carry resolvers now does: Clash `dns.nameserver`,
  Xray `dns.servers`, sing-box `dns.servers` (both schema generations), and
  the self-hosted `Bundle.DNS`. A link list has nowhere to put one and gets the
  fallback. The DNS is read by the parser that already identified the format
  and travels on `ParsedSubscription`, so the format is decided once instead of
  being guessed again from a different angle.
- `Bundle.DNS` is still never set: the schema field exists, no admin surface
  writes it, so self-hosted configurations get the fallback (or the user's
  default) in practice.
- What does *not* survive the translation is the per-domain part of a JSON DNS
  block — Xray's `domains`/`expectIPs` filters, sing-box's `dns.rules`. mihomo
  expresses that as `nameserver-policy`, and adopting it would mean adopting a
  second routing language from a body we do not control. The resolver list is
  taken; the filters are not.
- The decoys look meaningful, or arbitrary, to a reader of the platform code:
  `1.1.1.1, 8.8.8.8` in NEDNSSettings, `172.19.0.2` on Android. This record is
  the defence against someone "fixing" per-config DNS by editing one, or
  swapping Android's for a public resolver.

## Where It Lives

- The decision itself — sanitation, scheme check, pins, the UDP test, the
  bootstrap list, the fallback, and the record of what was refused:
  `lib/core/dns_plan.dart`. The renderer emits this plan rather than
  deciding again, and the DNS screen reads the same object; that is what keeps
  the screen from describing a configuration the engine never got.
- Renderer (`dns` parameter, `engineShape`):
  `lib/core/mihomo_tun_config.dart`
- Screen and the two rows that lead to it:
  `lib/features/dns_screen.dart`, `NamesSection` on the routing page
  (`lib/features/config/routing_config_screen.dart`), and `RoutingRow`
  on the configuration screen — which carries the refusal count itself, so
  moving DNS a level deeper did not put it back out of sight
- Shared translation into mihomo's spelling:
  `lib/core/parsers/dns_servers.dart`
- Per-format mining: `_dnsServers` in `clash_config.dart`, `xray_config.dart`
  and `singbox_config.dart`; carried on `ParsedSubscription.dns`
- Persistence and plumbing: `lib/core/profiles/profile.dart`,
  `lib/core/norm_config.dart`, `lib/core/profiles/config_source.dart`,
  `lib/state/profiles/profiles_controller.dart`,
  `lib/core/vpn/network_extension_core.dart`
- Bundle schema: `anoya-web-panel/shared/normconfig/normconfig.go` (`Bundle.DNS`)
- The fake-address file across restarts:
  `native/mihomocore/engine/cachefile.go`
- OS-level decoy: `applyNetworkSettings` in
  `shared/apple/PacketTunnelProvider.swift`; `addDnsServer` in
  `android/app/src/main/kotlin/org/anoya/vpn/MihomoVpnService.kt`,
  with `kAndroidDnsDecoy` and the sniffer in `lib/core/mihomo_tun_config.dart`
- Tests: `test/dns_screen_test.dart`,
  `test/dns_sources_test.dart`,
  `test/mihomo_tun_config_test.dart`, `test/hot_switch_test.dart`
