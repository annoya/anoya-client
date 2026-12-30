# ADR-014: A tunnel that stops answering is healed by reloading the engine on its own config

## Status

Accepted

## Date

2026-09-30

## Context

A macOS tunnel survived a night of sleep and came back dead. From the engine
log: the last byte from the server arrived during a dark wake at 07:35; from
the next dark wake at 07:53 until the user reconnected at 11:11 the engine
completed about 17 000 REALITY handshakes with the same server, wrote the
request on every one of them, and read nothing back. DNS, dialled directly,
kept answering, so the machine looked online. A reconnect with the same config
worked within four seconds.

Nothing in the extension reacted: the provider had no `sleep`/`wake` handling,
and mihomo's own reaction to a network change — flushing the interface cache
and the resolver's connections when the default interface changes — never fired,
because the interface was `en0` before and after.

What exactly went stale inside the engine is not known. What is known is that
rebuilding the engine's state on the unchanged config cured it, and that the
reconnect that did so is itself a leak (ADR-002, ADR-004).

## Decision

**Recovery is the switch path with the running config.** `engine.Recover`
re-applies the last config that was applied successfully, on the same fd, and
closes the tracked connections through `PROXY` — what a location switch does,
except that DIRECT connections stay: they were not what went silent. No
`stop`/`start`, no `setTunnelNetworkSettings`. The log level is restored
afterwards, because applying a config overwrites it from the YAML.

**One trigger: a watchdog inside the engine.** It reloads only a tunnel that
has actually stopped answering. The provider's `sleep()` and `wake()` do not
reload anything: they pause and resume the watchdog (below).

**The watchdog judges only connections through `PROXY`, and only by bytes that
came back** (ADR-010). Once a second it samples the trackers whose chain holds
the group. A connection that sent something and got nothing within 5 s, or
closed without a single byte back, is unanswered. A connection that closed
between two samples is judged by its tracker's final counters, not by the last
sample: a lookup is often seen before its answer and gone after it. The tunnel is stalled when
nothing at all came back through `PROXY` for 15 s *and* connections to at least
3 different destinations went unanswered in that window. Destinations, not
connections: on an idle device one app retrying one host the server cannot
reach (a server-side block, an address family the server lacks) produces a miss
every few seconds and nothing else; counted by connections, that is a stall,
and the back-off would reload the engine on it up to every ten minutes all
night, dropping every long-lived connection each time.
An idle tunnel, one dead destination, and a machine without network (the dial
fails, so no tracker exists) are not stalls.

**Silence is a suspicion; a probe confirms it.** Sparse traffic through
`PROXY` — split tunnelling, a device dozing — makes fifteen silent seconds
ordinary, and three hosts that never answer are then enough to look like a
stall. So before reloading, the watchdog sends the connection check's own probe
(ADR-010: `URLTest` on `PROXY`, the address and timeout from Advanced). An
answer calls the reload off and counts as the server answering. The probe can
only veto: with the check switched off, or in a subscription run by its own
rules (no `PROXY` group), silence decides alone, as before.

The address rides the engine config on its own line
(`anoya-probe: {url, timeout-ms}`), read by the wrapper and ignored by mihomo.
The config is what every platform already stores and hands over on a start
without the app, so the probe needs no channel of its own. Changing the check's
settings re-applies the config to a running tunnel, so "off" stops the probe at
once.

**It does not judge a device that is asleep or offline.** The provider pauses
it in `sleep()` and when the path is not satisfied, Android when no network
with internet is left; on resume the detector starts fresh. A reload cannot
help either state, and without the pause an offline device on a UDP transport
ends up telling the person the server is silent.

**It backs off.** After a recovery, or a suspicion the probe called off, the
next one waits at least a minute, then doubles up to ten; any byte back resets
the wait. A server that is really dead gets a reload every ten minutes and a
line in the log each time, not a loop.

## Invariants

- Recovery never stops the engine or re-applies the network settings; it is
  `reload` with the config the engine already runs.
- Only connections whose chain contains `PROXY` are watched; DIRECT traffic
  never keeps a dead proxy looking alive. Pinned by
  *TestOnlyConnectionsThroughTheProxyAreWatched*.
- One unreachable destination is never a stall, however often it is retried
  (*TestOneDeadDestinationOnAnIdleDeviceIsNotAStall*).
- A recovery closes only connections through `PROXY`
  (*TestARecoveryLeavesDirectConnectionsAlone*).
- Upload alone never counts as an answer. Pinned by the detector tests in
  `engine/watchdog_test.go`.
- An answer that lands between two samples is an answer
  (*TestAnAnswerBetweenSamplesIsNotAMiss*). With only some traffic tunnelled,
  the engine's own lookups may be all that goes through `PROXY`.
- A probe that answers calls the reload off; one that fails confirms it; with
  no probe configured nothing is sent (*TestAStallIsOnlyBelievedAfterAProbeFailsToo*).
- The probe address never appears in a log line (same test), and only a web
  address reaches the config (`test/mihomo_tun_config_test.dart`, *the watchdog
  probe*).
- `Recover` refuses when nothing is running
  (*TestRecoverWithoutARunningEngineRefuses*), so a watchdog tick after a stop
  cannot start anything.

## Alternatives Considered

### `MihomoStop` + `MihomoStart` on the same fd

Rejected: `Stop` re-creates the TUN listener empty, and sing-tun closes the
file it was given — the packet flow's own socket. The utun goes away, the
routes go with it, traffic leaves on `en0`, and the `Start` that follows gets a
dead fd.

### Restart the tunnel session (`cancelTunnelWithError`, reconnect)

Rejected: the routes are gone between stop and start. That is the reconnect
leak ADR-002 closes for switching, and the watchdog would reopen it
automatically, possibly every few minutes.

### Close connections only (sing-box's `ResetNetwork`)

Rejected as not enough on the evidence: every connection in the failed window
was new, and every one of them died. What cured it was rebuilding the engine's
state, so that is what recovery does.

### Reload on every `wake()`

What the provider did, three seconds after each wake. Rejected after an iPhone
log: iOS wakes the extension all the time — 6–9 times an hour by day, 40–69 by
night, 471 reloads in a day — and every reload closed every proxied connection
and rebuilt the WireGuard device, so calls, downloads and messengers' long
connections dropped about once a minute overnight. The watchdog, which reloads
only on evidence, never fired in the same log. Other clients leave the engine
alone on wake: ClashMetaForAndroid's screen-off/screen-on hook is empty on
purpose, and sing-box for Apple only pauses and resumes its service.

### Trigger on `NWPathMonitor` as well

Not done: the observed failure had no path change to trigger on, and the
watchdog covers path changes that do break the tunnel. Can be added on the
same `Recover` if a network switch is ever seen to need it.

### Probe with `URLTest` instead of watching traffic

Rejected as the *signal*: a request on a timer to a host the user did not ask
for (ADR-010), and it has false negatives. As a *confirmation* it is what the
watchdog now does: a false negative costs the reload silence would have caused
anyway, and a pass saves one.

### Read the transport's own liveness

A WireGuard handshake age is a fact, not a guess. Rejected for the reason
ADR-010 gives: mihomo keeps the device unexported, and VLESS has no session to
read.

## Evidence

From the engine log of the night that motivated this, per dark wake:

| minute | handshakes | reads from the server |
|---|---|---|
| 07:35 | 25 | 43 |
| 07:53 | 310 | 0 |
| 10:46 | 1814 | 0 |
| 11:10 | 3027 | 0 |
| 11:11 (after reconnect) | 1743 | 340 |

Recovery on a live stall has not been observed yet; the first `[watchdog]`
line after `[recover]` in a real log is what confirms that a reload is enough.

## Consequences

- A recovery closes every proxied connection. They were not getting answers
  anyway. DIRECT connections are left open.
- A stall seen by only one or two destinations — a device where a single app is
  in use — is not acted on until a third destination goes unanswered too.
- A recovery re-parses the config and re-reads local geo files; the engine
  still fetches nothing (AGENTS.md invariant 7).
- The watchdog lives in the engine, so Android and the Windows service run it
  too. It is the same reload those platforms already use for switching, but it
  has only been exercised on macOS.
- If the stale state is ever somewhere a reload does not rebuild, the watchdog
  will keep reloading on its back-off and the log will show it.

## Where It Lives

- `native/mihomocore/engine/watchdog.go` — the detector, the probe, the pause,
  the loop.
- `native/mihomocore/engine/engine.go` — `Recover`, the remembered config and
  its probe line.
- `lib/core/mihomo_tun_config.dart` — the probe line;
  `lib/state/vpn/connection_check_controller.dart` — re-applying it.
- `shared/apple/PacketTunnelProvider.swift`, `MihomoVpnService.kt` — the pause.
- Tests: `native/mihomocore/engine/watchdog_test.go`.
