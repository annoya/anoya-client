# ADR-003: Split tunneling as reusable rule sets, opt-in per configuration

## Status

Accepted. The `process-name` gating is superseded by ADR-022.

## Date

2026-08-09

## Context

Two audiences need routing rules for opposite reasons. A company wants a policy
it controls centrally — corporate hosts through the VPN, everything else direct,
and the employee should not be able to quietly opt out. A private user wants the
opposite: their own rules, different per configuration, changed on a whim.

Both audiences reuse policies across configurations: the same "work hosts
through the VPN" list applies to the corporate profile and to the backup one,
and a user with three subscriptions does not want to retype their exceptions
three times. So the question is where a policy lives and what binds it to a
configuration.

## Decision

**Rules live in named rule sets, global to the device.** A set has a direction
(`full` — everything tunnelled, rules are exceptions; `split` — only matching
traffic tunnelled) and an ordered list of rules, first match wins. A built-in
`Default` set always exists and cannot be deleted.

**A configuration points at a set, and routing is opt-in per configuration.**
`Profile.routingEnabled` defaults to off; with it off no set is read at all and
everything goes into the tunnel. The chosen set is remembered while off and
comes back when re-enabled, so the switch is not destructive.

**A split that tunnels nothing is applied as full.** A `split` policy with no
rule whose action is `proxy` — an empty set, one holding only exceptions, or one
whose tunnelled rules were all dropped for want of a geo database — would leave
a connected VPN carrying no traffic, with the user's own address showing and
"connected" on screen. It is rendered as `full` instead, keeping whatever
`direct` and `block` rules it has, whichever policy it came from. The set itself
is not rewritten: the first tunnelled rule makes it a split again.

**A server-managed policy wins and ignores the local switch.** For self-hosted
profiles, management delivers the policy; the configuration screen shows it
read-only and offers no toggle, because a local override would silently diverge
from what the control panel reports.

**LAN access is its own device-level switch, not a rule.** Five private-range
`IP-CIDR … direct` rules are prepended to whatever policy is in force, managed
or local, whenever "Local network direct" is on. It answers a different question
("should my printer be reachable") than a routing policy does.

**Geo rules need databases, and the app owns them.** `geoip` and `geosite` rules
depend on `geoip.metadb` / `GeoSite.dat`, downloaded by the app into the App
Group container (the engine's home directory) and refreshed weekly. The engine's
own `geo-auto-update` stays off: a 20+ MB fetch during tunnel start is exactly
what must not happen. That flag only stops periodic refreshes: a missing
database still makes mihomo download it *while parsing*, 90 s per file under the
engine lock, which overruns the `startTunnel` deadline. So the renderer always
emits empty `geox-url` sources, and a missing file fails the parse at once while
the previous config keeps running. Until the databases are present, geo rules
are dropped from the rendered config, with a log line and a visibly inactive row
in the UI.

**Geosite categories reach the engine as rule-set files, never as `GEOSITE`.**
The first `GEOSITE` rule makes mihomo verify `GeoSite.dat` by building the whole
`geosite:cn` matcher, whatever categories the config uses: on v1.19.33 that is
about 14 MB of heap kept and 60 MB allocated during the parse, which puts the iOS
extension past its jetsam cap (ADR-021) on every connect. Before each render the
app reads the categories the rules name out of `GeoSite.dat`, `@attributes`
applied, and writes them to `geosite/` in the container: suffixes and full names
as a `domain` list, keywords and regexes as a `classical` one, each only if
non-empty. The renderer replaces `GEOSITE,x` (top level and inside `AND`/`OR`/`NOT`)
with `RULE-SET` on those files, `OR` of both when a category has both, `NOT` for a
negated one; DNS policy names them as `rule-set:`. The lists are rebuilt when the
database changes; a category the database lacks, or one left empty by its
attributes, drops the rule.

**Rule-list providers reach the engine only as `type: file`, never `type:
http`.** mihomo fetches `http` providers inside config apply (20 s per file) and
only logs a failure, leaving a rule that matches nothing (ADR-005). The app
downloads each list itself, HTTPS only, into `rulelists/` in the container:
inside the engine home, because mihomo's `IsSafePath` refuses anything else.
The file is named by a digest of the URL, so two providers publishing different
lists under one name cannot collide and a refresh overwrites the file the
running config already names. A list is refetched once it is a week old. From a
panel, a `file` provider (the publisher's own disk), an `http://` URL and a name
the body never defined are dropped and counted, like `ext:` (ADR-005).

**Simple mode is a view over the same rules, not a second format.** A rule
shows there only if it is `geosite`/`geoip` with a single value and the action
the direction implies (split → proxy, full → direct; lists of values,
ADR-019); everything else sits under the
"Advanced rules" row, never hidden or dropped. Flipping the direction in Simple
re-tags those catalog rules, since the user changed what "selected" means, not
what is selected. In Advanced it changes only the direction: each rule carries
its own action and is read as written.

**A catalog service routes its addresses as well as its domains, where the
database has them.** Telegram's clients dial bare IPs over a protocol no
sniffer reads, and calls in WhatsApp go to bare IPs too, so a `geosite` rule
alone misses that traffic. A service whose operator has a tag in
`geoip.metadb` (telegram, netflix, twitter, google, and facebook for all of
Meta) names it in the catalog, and its Simple toggle writes and removes both
rules together; services sharing a tag keep it while any of them is on. The
address rule is `no-resolve`: with fake-ip a connection made by name never
carries a real address, so the rule reaches only connections made to a bare
IP and never costs a DNS lookup. A Simple set saved before a tag was added
gains the address rule when it is loaded. `geoip` accepts the database's
tags by name alongside country codes, so a misspelt code is still dropped
rather than rendered as a rule that matches nothing.

**Service icons are bundled, never fetched.** A request for a brand glyph would
tell the network which services the user is about to route.

**Rule types are gated by what the platform can enforce.** `process-name` asks
which local application owns a connection; only desktop can answer. On iOS and
Android the type is offered but disabled with a reason, and such rules arriving
from a desktop are shown inactive and dropped before rendering rather than
deleted from the set. The same holds for a panel's routing: `PROCESS-NAME` is
translated and left to the renderer, so it still works on desktop. mihomo
compares the whole file name, which on Windows ends in `.exe`; a set is shared
across platforms, so the stored name stays as typed and the Windows render adds
the `.exe` twin of any name without one.

When an outbound may lack UDP, each proxy rule is followed by the same
condition targeting REJECT. Mihomo skips the first rule only when the
chosen outbound cannot carry the datagram. This also protects split rules
before a DIRECT default and groups whose selected member changes at runtime.

Check GEOSITE availability against the base category, preserving negation and
attribute filters for the rule compiler.

## Invariants

- Precedence is fixed: server-managed policy, else the subscription's own
  routing while its switch is on (ADR-005), else the profile's rule set if
  routing is enabled, else nothing. LAN-direct rules are prepended on top in all
  cases (`routingPolicyFor` in `lib/core/routing_policy.dart`).
- A managed policy that management cannot read is an error, never an absent
  one. The client reads "no routing" as "unmanaged" and turns local rules
  back on, so a failed lookup answering an empty policy would lift the admin's
  policy for that connect; management answers 500 instead, and the connect
  fails visibly (`routingForList` in `anoya-web-panel/management/internal/httpapi/client_api.go`).
- A rule that cannot work on this device never reaches the engine config, and is
  never silently removed from the user's set either.
- `RoutingRule.isValid` mirrors the server-side validation. Values are
  interpolated into engine config text; an invalid one must not pass.

## Alternatives Considered

### Rules stored inside each configuration

Rejected: it makes reuse impossible — the same policy has to be retyped per
configuration and drifts between copies. Named, shared sets are how Happ solves
the same problem.

### Let the local switch override a server-managed policy

Rejected. The server owns that policy; a client-side "off" would contradict what
the admin sees in the panel. Considered explicitly and declined — even though in
this product the server is often the user's own.

### Fold LAN access into the rule list

Rejected: it is a device-level decision that must hold under a managed policy
too, and a user who wants their NAS reachable should not have to understand
CIDR ordering.

### Let the engine download geo databases itself

Rejected: it would fire during tunnel start, on a connection that is not up yet,
for tens of megabytes.

### Keep `GEOSITE` and patch mihomo's database check

Rejected: a fork to carry on every engine update, and every category would still
be built inside the extension's budget.

### A trimmed `GeoSite.dat` with a stub `cn`

Rejected: it works around the check rather than avoiding it, the engine reads the
database from the same fixed path the app's category index uses, and a rule that
does name `cn` brings the crash back.

### MetaCubeX's per-category `.mrs` files

Rejected: a second download source per category that can disagree with the
database the editor lists categories from.

### Hide `process-name` entirely on mobile

Rejected: the user then hunts for a feature they saw on their Mac. Showing it
disabled with the reason costs one line and answers the question.

## Consequences

- Rule sets are global, so editing one changes every configuration using it. The
  rule-set list shows the usage count for that reason.
- A set edited *inside the editor* on a live tunnel applies from the next
  connect; only toggling routing and switching sets apply hot. Accepted for now
  — the alternative is a hot reload per keystroke-ish edit.
- The client understands rule types (`domain-regex`, `geoip`, `geosite`,
  `rule-list`), the `no_resolve` flag and rule-list providers that
  `anoya-web-panel/shared/normconfig/routing.go` does not. A managed
  policy cannot carry any of them: the server rejects the types and drops the
  rest when it stores a profile. **Known divergence, not yet resolved.**
- Geo databases are ~25 MB on disk in the shared container, and the whole simple
  editor is unusable without them.

## Where It Lives

- `lib/core/rule_set.dart` — sets, storage, the built-in Default.
- `lib/core/profiles/profile.dart` — `ruleSetId`, `routingEnabled`.
- `lib/core/effective_config.dart` — `buildNormConfig`: the policy in
  force, geo gating, platform gating, LAN rules.
- `lib/core/routing_prefs.dart` — device-level prefs and LAN rules.
- `lib/core/geo_store.dart`, `geosite_index.dart` — databases.
- `lib/core/geosite_lists.dart` — geosite categories compiled to rule-set files.
- `lib/core/platform_support.dart` — `supportsProcessRules`.
- `lib/features/rule_set_editor_screen.dart` — the Simple and Advanced views.
- `lib/core/service_avatar.dart` — bundled service glyphs.
- `lib/core/rule_list_store.dart` — the provider's list files, on disk in
  the App Group container, refreshed weekly. Turning the switch off stops
  applying them but does not delete them: the switch promises to apply their
  rules, not to manage the disk, and deleting made changing one's mind cost the
  whole download again. The sweep for files nothing points at any more runs
  after a refresh, where a provider may genuinely have dropped a list.
- `lib/features/config/routing_config_screen.dart` — the page holding the
  controls for all three kinds of policy, reached by one row (`RoutingRow` in
  `routing_cards.dart`) from every configuration screen. Split off because these
  controls were the largest thing on a screen that answers a different question,
  and the part fewest people open.
- `anoya-web-panel/management/internal/store/routingprofiles.go`, `anoya-web-panel/shared/normconfig/routing.go`
  — the server half.
- Tests: `test/routing_simple_test.dart`, `test/status_strip_test.dart`
  (group `routing switch`), `test/routing_v2_test.dart`,
  `test/rule_list_store_test.dart`, `test/provider_routing_test.dart`,
  `test/geosite_lists_test.dart`,
  `test/mihomo_tun_config_test.dart` (*the engine is forbidden from fetching
  geo databases itself*).
