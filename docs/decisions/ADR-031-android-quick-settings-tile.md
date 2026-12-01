# ADR-031: A Quick Settings tile connects and disconnects on Android, from the tunnel's process

## Status

Accepted

## Date

2026-12-01

## Context

People asked for a way to connect from the notification shade, the way other
VPN apps on their phones do: a tile in Quick Settings that shows whether the
VPN is on and toggles it without opening the app. Opening the app just to press
Connect is the step they want gone.

The tunnel can already start without the app. Always-on and start at boot bring
up `MihomoVpnService` from the config the app last rendered
(`last_config.yaml`), and the texts it shows come from the `notice` map stored
next to it (ADR-024).

## Decision

- **One tile, `QuickTileService`, in the `:tunnel` process.** It reads
  `TunnelState` directly and refreshes on every status change while the shade
  shows it, so there is no IPC and no second copy of the state. Opening the
  shade starts the tunnel process if it is not running; an idle process means
  disconnected, which is what the tile then shows.
- **On while connecting or connected, off otherwise.** The subtitle (Android 10
  and later) is the server's label from the notice, or the configuration's name
  when there is no label: the same words the foreground notification uses,
  never an address. The notice carries the label as its own `server` key.
- **A tap starts the tunnel from the saved config,** exactly as always-on does:
  no subscription refresh and no re-render, so it connects to what the app last
  connected to. A start that fails says so in a notification, as any start
  without the app on screen does (ADR-024). A tap while on stops the tunnel the
  way the notification's Disconnect does.
- **The app opens instead** when the tile cannot connect by itself: no saved
  config yet, VPN consent not granted (or taken by another VPN app), or the
  system refusing a foreground-service start from the tile. The shade collapses
  and the person continues in the app.
- **Both actions are logged by name** (`TILE_START`, `TILE_STOP`), so a shared
  tunnel log tells a tile start from the app's, always-on's or the system's.

## Alternatives Considered

### Keep the tile in the app's process and ask the service over the binder

Rejected: the tile would bind the service just to read one string, and the
service already lives in `:tunnel` with `TunnelState`. The binder is for the
app, which needs it for reloads and checks anyway.

### Re-render the config from the app on a tile tap

Rejected: it means starting Flutter in the background for a tap that should be
instant, and always-on already proves the saved config is the right thing to
start from. A stale subscription is refreshed the next time the app runs.

### Home-screen widget or launcher shortcuts

Not done: nobody asked for them, and the tile covers "connect without opening
the app". Either can sit on the same `TILE_START`/`TILE_STOP` path later.
