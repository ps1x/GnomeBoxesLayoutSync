# GNOME Boxes Layout Sync

Sync keyboard layout from a GNOME Wayland host into GNOME Wayland guests running in GNOME Boxes.

- [`install-host.sh`](/home/ps1x/Projects/snake/install-host.sh)
- [`install-guest.sh`](/home/ps1x/Projects/snake/install-guest.sh)
- [`uninstall-host.sh`](/home/ps1x/Projects/snake/uninstall-host.sh)
- [`uninstall-guest.sh`](/home/ps1x/Projects/snake/uninstall-guest.sh)

## Supported setup

- Host: GNOME on Wayland
- Guest: GNOME on Wayland
- Hypervisor UI: GNOME Boxes
- Network model: Boxes default guest -> host reachability via `10.0.2.2`

## Install

On the host:

```bash
bash install-host.sh
```

On each guest:

```bash
bash install-guest.sh
```

If the guest installer says the extension DBus API is not active, log out of the
GNOME session once and rerun `bash install-guest.sh`.

## Uninstall

On the host:

```bash
bash uninstall-host.sh
```

On each guest:

```bash
bash uninstall-guest.sh
```

## How it works

- The host watches `org.gnome.desktop.input-sources mru-sources`.
- Each guest opens a persistent TCP connection to the host.
- The host pushes a small JSON message when the host layout changes.
- A GNOME Shell extension inside the guest switches the guest input source.

## Host config

Written to `~/.config/layout-sync-host.env`:

```ini
LAYOUT_SYNC_HOST_BIND=0.0.0.0
LAYOUT_SYNC_HOST_PORT=8765
LAYOUT_SYNC_POLL_INTERVAL=0.1
LAYOUT_SYNC_AUTH_TOKEN=change-me
```

## Guest config

Written to `~/.config/layout-sync-guest.env`:

```ini
LAYOUT_SYNC_HOST=10.0.2.2
LAYOUT_SYNC_HOST_PORT=8765
LAYOUT_SYNC_RECONNECT_DELAY=1.0
LAYOUT_SYNC_SOCKET_TIMEOUT=10.0
LAYOUT_SYNC_AUTH_TOKEN=change-me
```

## Logs

Host:

```bash
journalctl --user -u layout-sync-host.service -f
```

Guest:

```bash
journalctl --user -u layout-sync-guest.service -f
```
