# ADR-009: Amnezia Premium as a fourth domain, with its transport borrowed

## Status

Accepted

## Date

2026-08-31

## Context

Amnezia sells VPN subscriptions handed out as a `vpn://` key. Supporting them
is not the same problem as supporting a panel. A panel publishes a list of
servers and the client reads it; Amnezia's gateway publishes only a list of
*places*, and issues a server — address, keys, routes, resolvers and an expiry
— one at a time, when asked. Their gateway also refuses to answer a client it
does not recognise, speaks only in RSA+AES envelopes, and, where it appears to
be blocked, expects the client to find its way around through a pool of proxies
published on S3.

Two protocols are involved: AmneziaWG, which is WireGuard with an obfuscation
layer, and VLESS, which this app already runs.

## Decision

**A fourth domain (ADR-005), not a variant of subscription.** `ProfileType.amnezia`
with all its specifics behind one nullable `Profile.amnezia` field and one
`ConfigSource` subclass. Adding it cost five `switch` arms and no new branches
anywhere else, which is the test the seam was built to pass.

**One new method on the `ConfigSource` seam: `resolveSelection`.** A source that
issues servers on demand needs somewhere to do it. The alternatives were worse:
fetching every location up front spends a device slot on places the user never
picks, and fetching at connect time inside the controller would put Amnezia's
name in code that must not know it exists.

**Location × protocol is one entry, not an entry with a protocol switch.** A
configuration is issued for the pairing, so changing either half is a round
trip to the gateway and a new key. A switch would look like a setting on the
current server; it is the choice of a different one.

**Show only what the gateway answered.** Premium carries an end date, a device
count and locations; free carries a description and nothing else. A dash where
a number would go, or "0 of 0 devices", asserts that a value exists and is
empty, which is a different claim from "they never said".

**The transport is borrowed, not reimplemented.** `libagw` — Amnezia's own Go
SDK, pinned as a submodule — is linked in. The envelope crypto would have been
a page of Dart; the censorship bypass would not, and getting it subtly wrong
would fail exactly where a user needs it most.

**The library lives in the app process on every platform**, because the engine
already holds a Go runtime in the tunnel process and two cannot share one. On
Apple it is a static archive in an xcframework, referenced once from Swift so
the linker keeps it; on Android a plain `.so` in `jniLibs`. Calls block for the
whole failover sweep, so they run in a worker isolate.

**A sweep runs until it finds a working proxy or runs out of them — no
deadline of ours.** Each step carries the library's own timeout (12 s a
request, 3 s a storage, 1 s a health check), so a sweep always ends; its length
is set by how many storages and proxies there are, and where they are all
blocked that is minutes. A deadline cut it before it reached the proxies, so
nothing was learned and the next call started the same sweep again — while
AmneziaVPN, with no deadline, got through. What stops a sweep is the user:
cancelling a connect cancels the call in flight through the library's cancel
handle, from the main isolate, because the blocking call owns the worker's only
thread.

**Calls take turns.** One runs at a time and starts from the state the previous
one left, so a config request right after an account request goes straight to
the proxy the first one found instead of sweeping in parallel. Calls queued
behind a cancelled connect are dropped without starting.

**The library's state outlives the process.** What a sweep learns — the
working proxy and the proxy lists — comes back as an opaque state blob after
every call and is kept in secure storage, because it holds bypass endpoints.
Without it every launch started cold: where the gateway is blocked, the first
request of the session sat through the full direct timeout and the S3 sweep
before a server could be issued, right when the user had just pressed Connect.

**Only the selected server is held, and a switch always re-asks.** Caching
more looks like a saving and is not: the account has a device limit, the
gateway rotates configs off it, and a peer the server has forgotten does not
refuse a WireGuard handshake — it ignores it. That reaches the user as a
tunnel that connects and carries nothing, which is the hardest failure in this
app to diagnose. The one place in use is kept so a connect does not pay a round
trip; everything else is a name until it is picked.

**Servers are issued when the selection changes, not when the user connects.**
The lazier version spends fewer device slots, and is wrong: the stored config
is what a system-initiated start runs — always-on, or the VPN switch in the
phone's settings — and that happens with no app in memory to fetch anything.
The config on disk must always be one the system can run alone.

**The gateway's resolvers ride the tunnel.** `dns1`/`dns2` are what Amnezia's
own client installs as the tunnel interface's DNS, so they are rendered pinned
(`#PROXY`). One of them is usually `100.64.0.1`, which exists only inside the
tunnel. Unpinned, mihomo dialled both directly: a WireGuard outbound resolves
every destination locally, so on Windows, where no direct query got an answer
(the tun runs with `strict-route` there), an AmneziaWG location connected and
resolved nothing
(`dns resolve failed: couldn't find ip`) while VLESS, resolved by the server,
worked; elsewhere the same queries left the device in plaintext.

**The interface never names Amnezia.** The gateway is Amnezia's and the code is
named after it, but the key format and the gateway serve resellers too: a key
can arrive carrying another provider's name and `service_type:
external-premium`, and its holder never bought anything from Amnezia. Every
user-visible string therefore reads the way a panel subscription's does —
"Subscription · 44 servers", "Renew the subscription", "Identified to your
subscription" — and the one name shown is the one the key carries, in the title
where a panel puts its host. That includes the copy rule SPEC-CLIENT §5 already
set for panels: everything is attributed to *the subscription*, never to "your
provider", because there is no company in the model to attribute it to. A wording that named Amnezia would not be a rough
edge but a false statement about who holds the user's money and who can fix
their problem.

**Amnezia Free is refused at import, not supported half-way.** Their gateway
asks for a CAPTCHA before issuing a free configuration, and this app has no
surface to show one — solving it on the user's behalf is not something to
build. A key that imported cleanly and then never connected would read as a
broken app; a refusal naming the reason sends the user to the client that does
work.

Concurrent requests for the same profile, country and protocol share one
in-flight issuance and key pair. Each caller applies the reply to its own
profile snapshot. Completion or failure releases the request so the next
explicit switch can ask again.

A connection attempt may save an issued server only while the attempt,
profile snapshot and selection are still current. A cancelled attempt can
finish after a retry, even when both target the same location.

While the app is running, `lib/core/amnezia/amnezia_renewal.dart` schedules
renewal of the selected server five minutes before expiry.
A live tunnel accepts the new server by hot reload before the app
replaces the profile. Concurrent syncs share this operation. On failure the
previous server stays selected and renewal is retried after a minute.

During a live manual switch or settings update, stage an issued peer until
reload succeeds. A background account response or config sync must not replace
the peer while the engine is deciding whether to accept it.

## Invariants

- The subscription key is a bearer credential: keychain only, never in
  `profiles.json`, never rendered, never logged, and no Source row shows it.
- The AmneziaWG private key is generated on the device and never sent. A
  configuration that comes back still carrying the placeholder is refused
  rather than run.
- A configuration is replaced before its stated expiry, not after: one that
  expires while the tunnel is coming up fails in the least explicable way there
  is. Changing the selection replaces it regardless of expiry.
- Obfuscation parameters are emitted exactly as issued. `version: 3` is set on
  every AmneziaWG outbound, whatever generation of parameters the server sent:
  the engine picks its AmneziaWG implementation by that number alone, and the
  3.x one reads the earlier parameter sets too.
- The poll treats this domain like any other source: `account_info` on the
  timer, at the app's default cadence unless the user says otherwise. The
  gateway has no header to ask in, and the poll floor is a floor, not a
  schedule.
- The app generates a UUID v4 for `installation_uuid` only when it has no
  usable ID in the keychain. Existing installations keep their ID.
  The gateway's device limit counts installations, so a fresh id per request
  would exhaust a user's subscription within a day; it is never taken from
  anything the gateway returns.
- No user-facing string in the domain names Amnezia; the provider's own name
  comes from the key. Pinned by a test that reads the source files and every
  translation, because the wording is easy to reintroduce and impossible to
  notice while testing against an Amnezia key.
- How the library reaches the app is per platform, and so is the way it can go
  missing: Apple links the c-archive into the app binary (a *symbol* problem),
  Android ships `libagw.so` inside the APK, Windows ships `libagw.dll` beside
  the executable, and Linux loads `lib/libagw.so` from the bundle. CMake
  requires the gateway on both desktop targets. Packaging loads it and
  checks every Dart binding so a missing dependency fails before release.
- The gateway's C symbols survive the archive. The app reaches libagw through
  `DynamicLibrary.process()`, so the names have to still be in the binary at
  runtime. An archive strips it — `STRIP_INSTALLED_PRODUCT` is on for the
  install action — and Xcode's default `STRIP_STYLE` of `all` empties both the
  symbol table and the dyld export trie, which turns every gateway call into a
  lookup failure. A local release build is never stripped, so the break shows
  up only in TestFlight. Both Apple projects therefore set
  `STRIP_STYLE = non-global` and pass `-Wl,-export_dynamic` next to the
  `-Wl,-u,_agw_*` list that pulls the archive members in.
- The gateway's RSA public key, storage endpoints and their fallbacks are
  build-time configuration, never committed; a build without them refuses
  Amnezia keys with a message that says so. The gateway endpoint is the one
  exception: it defaults to `http://gw.amnezia.org:80/`, the base address
  Amnezia subscriptions are served from, and a build may override it
  (`AGW_ENDPOINT`). The client identity the gateway is told about is *not*
  configuration either: `AmneziaEnv.clientName` is a fixed name, the version is
  the app's own, and no distribution channel is claimed.

## Alternatives Considered

### Reimplement the gateway transport in Dart

The envelope is RSA-PKCS1v1.5 over an AES key payload, and porting it is an
afternoon. The failover is not: it resolves an encrypted proxy list from S3,
health-checks a pool and replays the request through each candidate, with
heuristics for what "blocked" looks like. A second implementation of that would
diverge from theirs and fail in the one situation it exists for.

### A deadline on gateway calls

What the app had (45 s). Rejected: with seven storage hosts — fourteen list
objects for a premium key — and every one blocked, the storage step alone
takes 42 s, so the deadline fired before a single proxy
was tried, and the cached proxy list was never reached. AmneziaVPN's
controller has none.

### Merge libagw into the engine's Go module

One artifact instead of two. It puts the gateway in the tunnel process, where
the app cannot call it without an IPC round trip for something that is ordinary
HTTPS — and on Apple would mean asking a Network Extension to make requests on
the app's behalf while the tunnel is down.

### Keep WireGuard out of ordinary subscriptions

First rejected by leaving `wireguard` out of `kSubscriptionProxyTypes`, on the
premise that a panel listing a WireGuard server lists one we hold no key
material for. 3x-ui disproved it: its subscriptions carry the client's private
key with every WireGuard and AmneziaWG server, in all three formats it serves.
Those are now read (SPEC §4.2) and render as the same outbound a gateway key's
AmneziaWG does; all five generations a 3x-ui server offered were dialled
through the engine before this was accepted. What stays refused is the entry
the premise was about — a WireGuard server without a key — and it is counted
as unsupported.

## Consequences

- The app carries a second Go library, and a submodule pinning someone else's
  release. Their module path does not match their repository path, so the
  dependency is a local `replace` onto the submodule rather than a `go get`.
- Two endpoints are implemented out of the fourteen their client uses. Trials,
  purchases, captchas and the services catalogue are absent; a captcha
  challenge is reported as something to resolve in Amnezia's own app.
- VLESS and AmneziaWG have both been verified end to end against a live
  subscription; the AmneziaWG handshake was confirmed through the connection
  check (ADR-010) on a real device.
