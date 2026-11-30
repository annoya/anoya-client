# ADR-030: A subscription is offered to the app through `anoya://install-config?url=`, into the link field

## Status

Accepted

## Date

2026-11-28

## Context

Panels put a button per client on their subscription page. Remnawave's page
does it for every app it lists (`happ://add/…`,
`flclashx://install-config?url=…`, `koala-clash://install-config?url=…`). On a
phone that button is how people add a subscription. Without a scheme of our own
the only way in is copying the address.

Any web page can open a scheme link, not only the provider's page.

## Decision

- **One shape: `anoya://install-config?url=<subscription>`.** The Clash
  clients' shape, so a panel admin writes it by analogy. Only an `http(s)`
  address inside counts; anything else is ignored. `anoya://ruleset/…` stays a
  clipboard and QR format (ADR-018) and opens nothing.
- **It fills the field, it does not add.** The app pops to Home and opens the
  start screen with the address in the link field, recognised as a paste is.
  The user presses Continue. Same rule as a scanned QR (ADR-015).
- **It rides the launch action**, the slot a notification click already uses
  (ADR-024). Each platform puts the link there and Home takes it:
  - Android — an intent filter on `MainActivity` for host `install-config`,
    read into `VpnChannel.launchAction`, taken on resume.
  - iOS — a scene delegate registered through the plugin registrar
    (`ImportLinks`), taken on resume.
  - macOS — an app lifecycle delegate (`handleOpenURLs`), which also brings the
    window forward, like a notification click.
  - Windows and Linux — a cold start passes the link as an argument to `main`.
    A second instance hands it to the running one (`WM_COPYDATA`;
    `g_application_open`), which sends `open` on `vpn/notify`.
- **Registration** — `CFBundleURLTypes` on Apple, the intent filter on Android,
  `HKCR\anoya` from the installer on Windows, `x-scheme-handler/anoya` in the
  `.desktop` file on Linux.

## Invariants

- Only `anoya://install-config` with an `http(s)` `url` yields an address —
  `test/qr_payload_test.dart` (*our own import link*).
- The link lands in the field and nothing is added until Continue —
  `test/start_screen_test.dart` (*an import link fills the field…*).
- A desktop start and a running desktop app both turn the link into the launch
  action — `test/desktop_notices_test.dart`.

## Alternatives Considered

### Add the subscription straight away

One tap fewer. Rejected: any page can fire the link, and a configuration
nobody meant to add, possibly one that then routes traffic, is worse than one
press of Continue.

### `anoya://add/<url>`, Happ's shape

Works equally well. Not chosen: we are a mihomo client, and on Remnawave's
page every mihomo client uses `install-config?url=`.

### A package (`app_links`)

Covers the five platforms. Rejected: the launch action slot and the
single-instance code already exist on every platform, so the link is a few
lines in each, and a plugin would add its own Windows registry and Linux
handling next to ours.

## Where It Lives

- `lib/core/parsers/qr_payload.dart` — `subscriptionInImportLink`
- `lib/state/launch_action.dart`, `lib/features/home_screen.dart`,
  `lib/features/start_screen.dart`, `lib/main.dart`
- `android/app/src/main/AndroidManifest.xml`, `MainActivity.kt`
- `shared/apple/VpnChannel.swift` — `ImportLinks`; `ios/Runner/AppDelegate.swift`,
  `macos/Runner/AppDelegate.swift`, both `Info.plist`
- `windows/runner/main.cpp`, `flutter_window.cpp`, `windows/installer/Anoya.iss`
- `linux/runner/my_application.cc`, `notifier.cc`,
  `linux/packaging/org.anoya.desktop`
