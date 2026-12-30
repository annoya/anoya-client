# ADR-004: On-demand auto-connect, and why there is no kill switch

## Status

Accepted

## Date

2026-08-09

## Context

Two related asks, often confused with each other:

1. *"Connect automatically"* — the tunnel should come up on its own when the
   user is on an untrusted network, without opening the app.
2. *"Never let anything out unprotected"* — a kill switch: if the tunnel is not
   up, traffic must not flow at all.

Apple offers a mechanism for each: on-demand rules
(`NEOnDemandRule`, evaluated by the system) and `includeAllNetworks` (the
system drops everything that is not in the tunnel). They are frequently
presented as two settings on one screen, which is why they get conflated.

## Decision

**On-demand is implemented in full.** Rules mirror `NEOnDemandRule`: interface
kind (Wi-Fi / cellular / any), SSID list, DNS domains and servers, probe URL.
The system evaluates them; the app only compiles and installs them.

The state model has three distinct facts, deliberately kept apart:

- `enabled` — the user's intent, stored by us;
- `paused` — the user disconnected manually while on-demand was armed. A manual
  disconnect must not be undone half a second later by the system, so
  disarming happens *before* stopping the tunnel;
- `systemArmed` — what the OS reports back. Intent is not effect: the system
  only accepts on-demand once there is a tunnel configuration to start from,
  which is why the state "enabled but not yet armed" exists and is shown.

**The VPN profile is written one change at a time, from what the system
holds.** Starting, syncing the config, hot reloads, arming, disarming for a
manual stop and removal all go through one queue in `VPNManager`, and each
reloads the profile from the system before changing it. Two writes at once
fail with `IPC failed`; and a write that failed used to leave the in-memory
profile saying what was never saved — on-demand "off" while the system still
had it on — so the next manual stop saw nothing to disarm, stopped the tunnel,
and the rules brought it straight back, over and over. A failed write now
reloads the profile, and a manual stop retries the disarm once before giving
up and says so in the app log. The app sends its on-demand changes in the
order they were made, so the last one is what the system ends up with.

An on-demand update can wait for server issuance or config preparation.
A pause or newer preference change supersedes the pending update. A changed
profile or selection requires a fresh config before calling the system.
An issued server belongs only to the profile snapshot that requested it.

**The rendered engine config is persisted into `providerConfiguration`,** not
only passed in start options. An on-demand start comes from the OS with no
options at all; without the persisted copy the extension would have nothing to
run.

**Keeping that copy current never creates the VPN profile.** The first save of
a profile raises the system approval dialog, and that dialog belongs to an
explicit Connect or to arming on-demand, not to adding a configuration.
`syncConfig` updates an existing profile and does nothing without one.

**Arming is refused until a config is persisted.** Otherwise the OS starts the
extension, the extension fails for lack of a config, and the OS retries at
once: a connect/disconnect loop several times a second (`VPNManager.setOnDemand`).

**The session clock counts from the system's `NEVPNConnection.connectedDate`,**
not from when the app first saw the tunnel: the system switch or an on-demand
rule may have raised it long before the app opened. The app's own sighting
stands in until the system answers, and stays if it cannot
(`lib/state/vpn/session.dart`). The start time and the reason for an unexpected
stop can arrive after another session has started. Only replies for the
current session may update the clock or surface an error. On resume, a connected
client checks the start time again because a reconnect in the background can
leave the observed status unchanged.

**Removing the last configuration removes the system VPN profile,** so the user
is never left with an entry in System Settings that can still auto-start.
Disarming on-demand never creates a profile — asking for VPN permission in
order to turn something off is nonsense.

**There is no kill switch.** `includeAllNetworks` is not implemented and is not
planned as a toggle.

### Android (2026-08-30)

Android has no on-demand rules to compile. Its counterpart is the system's
**Always-on VPN** switch, which lives in system settings next to the system's
own kill switch ("Block connections without VPN"), and neither can be armed or
read by the app while the tunnel is down. So on Android the app ships no rule
editor, no Auto chip, and no toggle: an explainer screen and a button into the
system's VPN settings (`AlwaysOnScreen`). The saved config that a
system-initiated start runs is kept current by the same `syncConfig` calls that
maintain `providerConfiguration` on Apple. Verified end to end: always-on
enabled in system settings brings the tunnel up at boot with the app never
opened.

**Windows and Linux get one switch, because the facility is one condition.**
The tunnel there is our own service, started by the Service Control Manager or
systemd with the machine — so unlike Android there *is* something we can arm,
and unlike Apple there are no rules to arm it with. Settings → Connection carries an
`Auto-connect` switch, off by default; the app writes the answer into the
service's directory, and the service consults it at boot, when there is no app
to ask. It is not a memory of the last session: connecting and disconnecting
answer "now", the switch answers "every time this machine starts", and neither
touches the other. Service updates run in order so an earlier enable cannot
finish after a later disable and arm the next boot.

The first implementation had no switch and started the tunnel whenever a saved
config existed. That config is written on every sync of the selection, so a
person who had never pressed Connect got a VPN after rebooting — authority the
app does not have (ADR-005), with nowhere to decline it.

## Invariants

- Nothing brings a tunnel up on its own unless the user armed it: on-demand
  rules on Apple, the system's switch on Android, the `Auto-connect` switch on
  Windows and Linux. The presence of a saved config is never the arming
  (`TestBootConnectsOnlyWhenAutoConnectIsOn`; `test/auto_connect_test.dart`,
  "is off until somebody turns it on").
- The three on-demand facts are never collapsed into one boolean. "Off",
  "paused", "armed but not accepted by the system" and "working" are four
  different states and the UI names all four.
- A manual disconnect always wins over on-demand until the user connects again.
  Stop goes out without waiting for the pause to reach disk. Cancellation
  invalidates a pending start both while loading the profile and while
  rendering the platform configuration.
- On-demand changes reach the system one at a time and in order; the last one
  sticks (`test/on_demand_order_test.dart`).
- The persisted config is updated whenever the effective config changes
  (configuration added or switched, location changed, subscription refreshed,
  routing changed) — an on-demand restart must not resurrect a stale config.

## Alternatives Considered

### Ship `includeAllNetworks` as a "block traffic outside the VPN" toggle

Rejected on the merits, not for effort:

- It breaks LAN-direct entirely — printers, NAS, AirDrop.
- It makes captive portals unusable: the user cannot reach the hotel login page
  to get the connectivity the VPN needs.
- Mullvad, who did ship it, publicly document why they steer users away from it.

The honest version of this feature is a firewall (pf) that permits the tunnel
and the local network and drops the rest — and that is a different, larger
piece of work, not a checkbox.

### A single "auto-connect" switch instead of a rule editor (Apple)

Rejected where the system can evaluate rules: "auto-connect always" and
"auto-connect on untrusted Wi-Fi" are different products, and the reference
clients (Happ, Shadowrocket) all expose rules. Windows and Linux do ship one
switch, because there the only condition anything evaluates is the machine
starting (above).

### Persist the config only when arming on-demand

Rejected as redundant: the config is already written on every change that
affects it, and a second write path is one more thing to keep in step.

## Consequences

- The reconnect leak window stays open. ADR-002 closes it for switching, where
  the session survives; an ordinary stop → start still removes the routes. A pf
  kill switch is the only thing that would close it, and its acceptance test
  already exists in idea form: a socket bound to the physical interface
  (`curl --interface en0`) must be dropped by the firewall. On a healthy tunnel
  without a firewall that probe is "red" by definition, which is exactly why it
  is not part of `leak-check.sh` today.
- SSID conditions only apply on Wi-Fi or Any. When another interface is
  selected they are neither shown nor compiled, but the values are kept so
  switching back restores them.
- On-demand is an Apple mechanism. Android (always-on VPN) and desktop
  (a service) have their own equivalents; nothing in the model above is
  Apple-specific except the rule compiler.

## Where It Lives

- `lib/core/vpn/on_demand.dart` — the model, `statusLabel`, `armed`,
  `awaitingFirstConnect`.
- `lib/state/vpn/on_demand_controller.dart` — preferences, the update queue and
  the armed status reported by the system.
- `lib/state/profiles/profiles_controller.dart` — preparing the active
  configuration and applying it through `VpnCore` while the request is current.
- `lib/state/vpn/session.dart` — platform status, session time and unexpected stops.
- `lib/features/on_demand_screen.dart` and the rule/value screens.
- `shared/apple/VPNManager.swift` — `setOnDemand`, rule compilation,
  `persist` into `providerConfiguration`, `exclusively` (the write queue).
- `lib/features/home_screen.dart` — the `Auto` chip and the explanatory
  banner.
- `lib/state/vpn/auto_connect_controller.dart` and the switch in
  `lib/features/settings_screen.dart` — Windows and Linux.
- `native/mihomocore/service/service.go` — `set_auto_connect` and
  `StartSaved`, the only path that raises a tunnel with no app running.
- Tests: `test/on_demand_test.dart`, `test/status_strip_test.dart`,
  `test/auto_connect_test.dart`,
  `native/mihomocore/service/service_test.go`.
