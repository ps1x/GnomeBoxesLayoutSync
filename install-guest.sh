#!/usr/bin/env bash
set -euo pipefail

for cmd in python3 systemctl gdbus gnome-extensions; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
done

mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"

cat > "$HOME/.local/bin/layout_sync_guest_gnome.py" <<'PYEOF'
#!/usr/bin/env python3
"""Receive host layout updates and apply them in a GNOME guest."""

from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import time
from datetime import datetime


DEFAULT_HOST = os.environ.get("LAYOUT_SYNC_HOST", "10.0.2.2")
DEFAULT_PORT = int(os.environ.get("LAYOUT_SYNC_HOST_PORT", "8765"))
DEFAULT_TOKEN = os.environ.get("LAYOUT_SYNC_AUTH_TOKEN", "")
DEFAULT_RECONNECT_DELAY = float(os.environ.get("LAYOUT_SYNC_RECONNECT_DELAY", "1.0"))
DEFAULT_TIMEOUT = float(os.environ.get("LAYOUT_SYNC_SOCKET_TIMEOUT", "10.0"))


class GuestLayoutError(RuntimeError):
    """Raised when guest-side layout switching fails."""


def log(message: str) -> None:
    stamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{stamp}] {message}", flush=True)


def run_command(command: list[str]) -> str:
    result = subprocess.run(
        command,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        stderr = result.stderr.strip() or result.stdout.strip() or "no output"
        raise GuestLayoutError(f"command failed ({' '.join(command)}): {stderr}")
    return result.stdout.strip()


def apply_layout(payload: dict[str, object]) -> str:
    if payload.get("schema_version") != 1:
        raise GuestLayoutError("unsupported schema version")
    if payload.get("event") != "layout.current":
        raise GuestLayoutError(f"unsupported event {payload.get('event')!r}")

    layout = payload.get("layout")
    if not isinstance(layout, dict):
        raise GuestLayoutError("missing layout object")

    source_id = str(layout.get("source_id") or "").strip()
    layout_code = str(layout.get("layout_code") or "").strip()
    if not source_id and not layout_code:
        raise GuestLayoutError("missing layout identifiers")

    return run_command(
        [
            "gdbus",
            "call",
            "--session",
            "--dest",
            "org.gnome.Shell.Extensions.LayoutSync",
            "--object-path",
            "/org/gnome/Shell/Extensions/LayoutSync",
            "--method",
            "org.gnome.Shell.Extensions.LayoutSync.SetLayout",
            source_id,
            layout_code,
        ]
    )


def send_json_line(file_obj, payload: dict[str, object]) -> None:
    file_obj.write(json.dumps(payload, separators=(",", ":")).encode("utf-8") + b"\n")
    file_obj.flush()


def read_json_line(file_obj) -> dict[str, object] | None:
    line = file_obj.readline()
    if not line:
        return None
    return json.loads(line.decode("utf-8"))


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Receive GNOME host layout changes over a persistent TCP stream."
    )
    parser.add_argument("--host", default=DEFAULT_HOST, help="Host address.")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help="Host port.")
    parser.add_argument("--auth-token", default=DEFAULT_TOKEN, help="Shared host token.")
    parser.add_argument(
        "--reconnect-delay",
        type=float,
        default=DEFAULT_RECONNECT_DELAY,
        help="Seconds before reconnect after a disconnect.",
    )
    parser.add_argument(
        "--socket-timeout",
        type=float,
        default=DEFAULT_TIMEOUT,
        help="Socket timeout in seconds.",
    )
    return parser


def main() -> int:
    args = build_arg_parser().parse_args()
    last_sequence: int | None = None
    guest_name = socket.gethostname()

    while True:
        try:
            with socket.create_connection((args.host, args.port), timeout=args.socket_timeout) as sock:
                sock.settimeout(None)
                file_obj = sock.makefile("rwb")
                send_json_line(
                    file_obj,
                    {
                        "type": "hello",
                        "guest_name": guest_name,
                        "auth_token": args.auth_token,
                    },
                )
                ack = read_json_line(file_obj)
                if not ack or ack.get("type") != "hello_ack" or not ack.get("ok"):
                    raise GuestLayoutError(f"unexpected hello response: {ack!r}")

                log(f"connected host={args.host}:{args.port}")

                while True:
                    payload = read_json_line(file_obj)
                    if payload is None:
                        raise ConnectionError("host closed connection")
                    if payload.get("type") == "error":
                        raise GuestLayoutError(str(payload.get("error") or "remote error"))

                    sequence = int(payload.get("sequence"))
                    if sequence == last_sequence:
                        continue

                    result = apply_layout(payload)
                    log(f"applied seq={sequence} result={result}")
                    last_sequence = sequence
        except (OSError, ConnectionError) as exc:
            log(f"connection lost detail={exc}")
        except (GuestLayoutError, ValueError, json.JSONDecodeError) as exc:
            log(f"sync failed detail={exc}")
        time.sleep(args.reconnect_delay)


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

chmod 0755 "$HOME/.local/bin/layout_sync_guest_gnome.py"

mkdir -p "$HOME/.local/share/gnome-shell/extensions/layout-sync@local"

cat > "$HOME/.local/share/gnome-shell/extensions/layout-sync@local/metadata.json" <<'METAEOF'
{
  "uuid": "layout-sync@local",
  "name": "Layout Sync",
  "description": "Switches GNOME input sources from a local DBus API for VM layout sync.",
  "shell-version": ["49", "48", "47", "46", "45"]
}
METAEOF

cat > "$HOME/.local/share/gnome-shell/extensions/layout-sync@local/extension.js" <<'EXTEOF'
import Gio from 'gi://Gio';
import * as Keyboard from 'resource:///org/gnome/shell/ui/status/keyboard.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BUS_NAME = 'org.gnome.Shell.Extensions.LayoutSync';
const OBJECT_PATH = '/org/gnome/Shell/Extensions/LayoutSync';

const IFACE_XML = `
<node>
  <interface name="org.gnome.Shell.Extensions.LayoutSync">
    <method name="SetLayout">
      <arg type="s" name="source_id" direction="in"/>
      <arg type="s" name="layout_code" direction="in"/>
      <arg type="b" name="ok" direction="out"/>
      <arg type="s" name="detail" direction="out"/>
    </method>
  </interface>
</node>`;

class LayoutSyncDbus {
  SetLayout(sourceId, layoutCode) {
    const manager = Keyboard.getInputSourceManager();
    const sources = Object.values(manager.inputSources ?? {});
    const wanted = `${sourceId}`.toLowerCase();
    const wantedCode = `${layoutCode}`.toLowerCase();

    let matched = sources.find(source => {
      const id = `${source.id ?? ''}`;
      const xkbId = `${source.xkbId ?? ''}`;
      const shortName = `${source.shortName ?? ''}`.toLowerCase();
      const displayName = `${source.displayName ?? ''}`.toLowerCase();
      return (
        id === sourceId ||
        xkbId === sourceId ||
        id === layoutCode ||
        xkbId === layoutCode ||
        shortName === wanted ||
        shortName === wantedCode ||
        displayName.includes(wanted) ||
        displayName.includes(wantedCode) ||
        id.startsWith(`xkb:${sourceId}:`) ||
        id.startsWith(`xkb:${layoutCode}:`) ||
        xkbId.startsWith(`${sourceId}+`) ||
        xkbId.startsWith(`${layoutCode}+`)
      );
    });
    let matchedBy = 'source_id';

    if (!matched && layoutCode) {
      matched = sources.find(source => {
        const id = `${source.id ?? ''}`;
        const xkbId = `${source.xkbId ?? ''}`;
        const shortName = `${source.shortName ?? ''}`.toLowerCase();
        const displayName = `${source.displayName ?? ''}`.toLowerCase();
        return (
          id === layoutCode ||
          xkbId === layoutCode ||
          shortName === wantedCode ||
          displayName.includes(wantedCode) ||
          id.startsWith(`xkb:${layoutCode}:`) ||
          xkbId.startsWith(`${layoutCode}+`)
        );
      });
      matchedBy = 'layout_code';
    }

    if (!matched)
      return [false, `unsupported:${sourceId}:${layoutCode}`];

    const current = manager.currentSource;
    if (current && current.id === matched.id)
      return [true, `already-active:${matched.id}`];

    matched.activate(true);
    return [true, `applied:${matched.id}:${matchedBy}`];
  }
}

export default class LayoutSyncExtension extends Extension {
  enable() {
    this._dbusImpl = Gio.DBusExportedObject.wrapJSObject(IFACE_XML, new LayoutSyncDbus());
    this._dbusImpl.export(Gio.DBus.session, OBJECT_PATH);
    this._dbusOwnerId = Gio.bus_own_name_on_connection(
      Gio.DBus.session,
      BUS_NAME,
      Gio.BusNameOwnerFlags.REPLACE,
      null,
      null
    );
  }

  disable() {
    if (this._dbusImpl) {
      this._dbusImpl.unexport();
      this._dbusImpl = null;
    }
    if (this._dbusOwnerId) {
      Gio.bus_unown_name(this._dbusOwnerId);
      this._dbusOwnerId = 0;
    }
  }
}
EXTEOF

cat > "$HOME/.config/systemd/user/layout-sync-guest.service" <<'SVCEOF'
[Unit]
Description=GNOME guest keyboard layout sync client
After=graphical-session.target network-online.target
Wants=graphical-session.target network-online.target

[Service]
Type=simple
EnvironmentFile=%h/.config/layout-sync-guest.env
ExecStart=/usr/bin/python3 %h/.local/bin/layout_sync_guest_gnome.py --host ${LAYOUT_SYNC_HOST} --port ${LAYOUT_SYNC_HOST_PORT} --auth-token ${LAYOUT_SYNC_AUTH_TOKEN} --reconnect-delay ${LAYOUT_SYNC_RECONNECT_DELAY} --socket-timeout ${LAYOUT_SYNC_SOCKET_TIMEOUT}
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
SVCEOF

cat > "$HOME/.config/layout-sync-guest.env" <<'ENVEOF'
LAYOUT_SYNC_HOST=10.0.2.2
LAYOUT_SYNC_HOST_PORT=8765
LAYOUT_SYNC_RECONNECT_DELAY=1.0
LAYOUT_SYNC_SOCKET_TIMEOUT=10.0
LAYOUT_SYNC_AUTH_TOKEN=change-me
ENVEOF

systemctl --user daemon-reload
systemctl --user disable --now layout-sync-guest.service >/dev/null 2>&1 || true
systemctl --user disable --now layout-sync-guest-gnome.service >/dev/null 2>&1 || true
for _ in $(seq 1 20); do
  if gnome-extensions info layout-sync@local >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if gnome-extensions info layout-sync@local >/dev/null 2>&1; then
  gnome-extensions disable layout-sync@local >/dev/null 2>&1 || true
  gnome-extensions enable layout-sync@local
else
  echo "Extension was installed on disk but GNOME did not register it in the current session." >&2
  echo "Log out and back in once, then rerun this script." >&2
  exit 1
fi

for _ in $(seq 1 20); do
  if gdbus introspect --session \
    --dest org.gnome.Shell.Extensions.LayoutSync \
    --object-path /org/gnome/Shell/Extensions/LayoutSync >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if ! gdbus introspect --session \
  --dest org.gnome.Shell.Extensions.LayoutSync \
  --object-path /org/gnome/Shell/Extensions/LayoutSync >/dev/null 2>&1; then
  echo "Extension is installed but the DBus API is not active in this GNOME session." >&2
  echo "Log out and back in once, then rerun this script." >&2
  exit 1
fi

systemctl --user enable --now layout-sync-guest.service
systemctl --user restart layout-sync-guest.service

sleep 1
if ! systemctl --user is-active --quiet layout-sync-guest.service; then
  echo "Guest service failed to start." >&2
  journalctl --user -u layout-sync-guest.service -n 50 --no-pager >&2 || true
  exit 1
fi

echo "Guest layout sync installed and started."
echo "Config: $HOME/.config/layout-sync-guest.env"
echo "Logs: journalctl --user -u layout-sync-guest.service -f"
