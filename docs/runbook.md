# Runbook

Procedures that are easy to get wrong and expensive to rediscover. Commands
assume the repository root unless a `cd` is shown.

## Verify there is no leak

The only proof that traffic stays inside the tunnel is packet capture on the
physical interface. Run this while the tunnel is up, then switch locations and
configurations in the app while it watches.

```bash
sudo scripts/leak-check.sh        # until Ctrl-C
sudo scripts/leak-check.sh 120    # or for N seconds
```

It generates ICMP, TCP, UDP/443 and DNS toward fixed public resolvers, captures both the
physical interface and the utun, and fails on any test packet seen outside the
tunnel. Reading the result:

- `CLEAN` requires three healthy captures and a UDP/443 probe inside the tunnel.
- `INCONCLUSIVE` (exit 2) means the capture or its positive control failed.
- `ICMP LEAK … also went through utun` — the engine forwarded it itself; check
  that `disable-icmp-forwarding: true` is in the config in force (reconnect to
  apply a newer one).
- `ICMP LEAK … nothing inside utun` — the OS never handed it to the tunnel: a
  routing problem, not an engine one.
- `LEAK: N TCP/UDP/DNS packets` — a real leak. Note the timestamps against what
  you were doing; bursts at switch moments mean the network settings were
  re-applied on a live session, which must never happen (ADR-002).

`1.1.1.1` is deliberately absent from the targets: it is the engine's own DoH
upstream and would produce false positives.

To confirm a switch actually took effect, watch the engine log for
`[egress] <server>:443 reachable after reload, from <local address>`. A local
address belonging to `en0` proves the socket left through the physical
interface; `172.19.0.1` would mean it went into the tunnel.

On iOS the same capture is done from a Mac with `rvictl -s <device-udid>`, which
creates a virtual interface mirroring the device's traffic; the tcpdump filters
are identical.

## Build

Use the Flutter SDK from `.fvmrc` and Go from `.go-version`. Install Python
3.9+ and initialize the gateway submodule before opening the project.
With FVM, run `fvm use` to configure the local VS Code SDK and use
`fvm flutter` for direct Flutter commands.

```bash
git submodule update --init --recursive
flutter pub get
# On Android build hosts, install the pinned NDK in the project SDK.
sdkmanager "ndk;$(cat android/ndk-version)"
```

Run Flutter from VS Code or the CLI, or build the shared Runner scheme
in Xcode. The scheme prepares both frameworks before Xcode plans the build.
A build phase checks them again because Xcode can continue after a failed
scheme pre-action. Gradle prepares the engine AAR and the gateway libraries
before resolving the app's local dependency. Bash and Go must be on PATH.
CMake builds the desktop service and gateway before the Flutter runner.
On Windows, put Git for Windows, Python and x64 MinGW-w64 GCC on PATH.
The first Windows build downloads Wintun and verifies its pinned SHA-256.
Linux needs GCC or Clang. Use the installer or distribution package to
register the system service. Building the runner alone does not install it.
The app wrapper scripts prefer FVM when installed.

```bash
./scripts/build.sh macos
./scripts/build.sh ios build --simulator
./scripts/build-android.sh
./scripts/build-windows.sh    # Git Bash and Inno Setup 6
flutter build linux --release && ./scripts/build-linux-packages.sh
```

To prepare native dependencies separately or diagnose a stale artifact,
run the corresponding command from the repository root. Add `--check` to
fail on a stale artifact without rebuilding.

```bash
scripts/ensure-native.py apple
scripts/ensure-native.py android
python scripts/ensure-native.py windows
scripts/ensure-native.py linux
(cd native/mihomocore && GOWORK=off go test . ./engine ./mobile)
python3 scripts/test-native-cache.py
```

The desktop packaging scripts load the bundled gateway and check its Dart
exports on the target OS. To run just these checks after a release build:

```bash
python scripts/verify-native.py build/windows/x64/runner/Release
python3 scripts/verify-native.py build/linux/x64/release/bundle
```

After archiving, run `scripts/verify-native.py path/to/Runner.xcarchive`
or `scripts/verify-native.py path/to/universal.apk`. APK verification uses
`ANDROID_HOME`, Android command-line tools and the pinned NDK.

## Run on an iOS device

A debug Flutter build **dies immediately** when launched from the home screen:
Dart runs under JIT there, and iOS forbids JIT without an attached debugger.
That is not a bug in the app.

```bash
flutter run --release -d <device-id>    # flutter devices for ids
```

Or in Xcode: Product → Scheme → Edit Scheme → Run → Build Configuration →
Release. NetworkExtension does not work in the simulator at all; tunnel work
requires a physical device.

## Geo databases

`geoip.metadb` and `GeoSite.dat` live in the App Group container (the engine's
home directory) and are downloaded by the app, never by the engine — a 20+ MB
fetch during tunnel start is exactly what must not happen. The app refreshes
them weekly.

In the UI: Settings → GeoIP & GeoSite, or the banner in the routing editor. Geo
rules stay inactive until both files are present, and the simple routing editor
is entirely unusable without them.

## Server side

Server tests, image pushes and deploy live in the
[anoya-web-panel](https://github.com/anoya/anoya-web-panel) repository's
runbook. What matters from this side: during MVP an upgrade may wipe the
server's data volume and redeploy, so nothing the client stored about a server
survives it by contract.

## UI changes

The mockup comes first and is validated before any code:

1. Edit `design/ui-spec.html`.
2. Open it in a browser, run `design/check.js` in the console — it must
   report `{"violations":0}`.
3. Then write the code, taking the numbers from the same place
   (`lib/core/theme.dart`, `lib/core/ui.dart`).

## Reading tunnel logs

Logs from inside the extension are fetched over IPC, not by reading the shared
container — reading it from the host triggers a TCC prompt about other
applications' data. In the app: Settings → Logs, which shows the app, tunnel and
engine journals and can export all three as a zip.

If collection is switched off, the engine writes nothing at all (the level is
pushed into the running engine, not only set in the config) while console output
continues. On a live tunnel the switch takes effect immediately.
