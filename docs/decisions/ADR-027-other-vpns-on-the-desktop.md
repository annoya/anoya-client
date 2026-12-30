# ADR-027: On the desktop, DNS protection is the user's choice and off by default; an Amnezia config's routing is server routing

## Status

Accepted. Replaces the `strict-route` part of ADR-008.

## Date

2026-10-30

## Context

Business users run a corporate VPN (NetBird, Cisco, OpenVPN) next to Anoya on
Windows. With Anoya connected, corporate resources stopped opening.

- `strict-route` was always on where the engine owns the device (Windows,
  Linux). On Windows sing-tun then installs WFP filters that block port 53 on
  every adapter except ours and the engine's own process. A corporate VPN
  resolves its names on its own adapter, so those lookups were blocked.
- ADR-008 turned it on to stop Windows asking the provider's resolver in
  parallel (Smart Multi-Homed Name Resolution). That was reasoned, not
  measured. Fake-ip answers from the engine come back first, so what the
  filters prevent is the provider seeing the names, not wrong answers.
- Clash Verge Rev, FlClash and Mihomo Party ship `strict-route` off. sing-box
  warns it can break other software on Windows.
- Amnezia's business customers point an AWG server at only some networks
  (`allowed_ips`), or give an Xray config a `routing` block, so other VPNs keep
  their traffic. We ignored both: every config was a full tunnel.

## Decision

- **DNS protection is a switch** under Settings → DNS on Windows and Linux,
  off by default, in its own group below the resolvers: it first sat in
  Advanced, and people looked for it next to the other DNS settings. On renders
  `strict-route: true`; off omits it. The explanation behind the group's info
  glyph says what each side costs. It changes only with the tunnel down:
  `strict-route` is part of the `tun` section, and a reload that changes that
  section re-creates the device (ADR-002).
- **`allowed_ips` from an AWG config is server routing.** Anything other than
  `0.0.0.0/0` becomes provider routing: split, one `ip-cidr → proxy` rule with
  those networks (a bare address gets `/32` or `/128`; a list or a comma string
  is read; invalid entries are skipped and logged). The user sees and switches
  it like a subscription's routing. It is replaced on every issued server.
  An imported WireGuard/AmneziaWG `.conf` reads its peer's `AllowedIPs` the
  same way, once, at import.
- **An Xray config's `routing` block is server routing too.** Rules with only
  `ip` or only `domain` map to routing rules in their order, the action from
  the outbound's protocol (freedom direct, blackhole block, the rest proxy). A
  rule covering every network and port, or the first outbound when there is
  none, is the default: direct makes it split, proxy makes it full. Rules with
  other conditions (`port`, `protocol`, `inboundTag`…) are narrower than our
  routing can say; they are skipped and counted in the log.
- **A subnet rule resolves names.** With fake-ip a connection made by name has
  no address, so an `ip-cidr` rule with `no-resolve` sees only connections to a
  bare IP: a server's network list would send every site direct. `ip-cidr`
  carries `no-resolve` only when the rule says so — the LAN rules and imported
  rules that had it. The cost is one cached lookup per name that reaches the
  rule.
- **An explicit rule about a private subnet beats Local network direct.**
  `ip-cidr` values inside the LAN ranges go before the LAN rules, in their own
  order; the rest of the routing stays after. Otherwise a server routing
  `10.20.0.0/16` would be silently overridden.

In subscription mode keep explicit IP-CIDR routes within the LAN ranges
immediately before the general LAN bypass. Preserve their targets and options,
and preserve the provider's original order when LAN bypass is off.

## Invariants

- No `strict-route` unless asked for — `test/mihomo_tun_config_test.dart`
  (*leaves other adapters' DNS alone unless protection is on*).
- The switch exists only where the tunnel is ours, and starts off —
  `test/connection_check_test.dart` (*the screen*).
- A full tunnel brings no routing; a network list routes only those networks —
  `test/amnezia_config_test.dart` (*an AWG location*, *an xray routing block*).
- A subnet rule matches names that resolve into it —
  `test/mihomo_tun_config_test.dart` (*a subnet rule also catches names that
  resolve into it*).
- Private subnets named by a rule are not swallowed by LAN direct —
  `test/routing_v2_test.dart` (*local network direct*).

## Alternatives Considered

### Keep protection on, add exceptions for corporate domains and subnets

Not chosen as the first step. Subnets would be `route-exclude-address`, but
corporate names still need the corporate resolver, which the WFP filters
block for everyone but the engine, and the engine binds its dials to the
physical adapter. Making it work means naming the adapter per resolver or
forking sing-tun to permit port 53 to excluded addresses. It may still come
on top of the switch.

### Turn protection off only for configs that are not a full tunnel

What WireGuard for Windows does. Rejected as the only rule: with a
subscription's or the user's routing, every packet still enters the tun, so
the corporate VPN breaks the same way.

### `allowed_ips` as tun `route-address`

Closer to WireGuard: other traffic would never reach the engine. Not chosen:
it is a second split mechanism next to routing, invisible in the routing UI,
and fake-ip addresses would need their own route. With protection off, a
corporate VPN's own routes and resolver are expected to keep working; not yet
checked on Windows with NetBird.

## Consequences

- With protection off, the provider's resolver may see the names the user
  looks up on Windows. Not measured how often.
- Corporate names still resolve only through the corporate VPN's own DNS;
  Anoya has no per-domain resolver for them.
- Gateway keys only: a `vpn://` key carrying a self-hosted AWG config is still
  not imported.

## Where It Lives

- `lib/core/routing_prefs.dart` — `dnsProtection`, `withLanDirect`, `withinLan`.
- `lib/core/mihomo_tun_config.dart` — `strictRoute`.
- `lib/core/vpn/network_extension_core.dart`, `lib/core/effective_config.dart`.
- `lib/features/dns_settings_screen.dart`.
- `lib/core/amnezia/secondary_config.dart` — `allowedIpsRouting`, `xrayRouting`.
- `lib/core/amnezia/amnezia_source.dart` — routing set on issue.
- `lib/core/parsers/wireguard_config.dart` — `AllowedIPs` of a `.conf`.
