#!/usr/bin/env bash
set -euo pipefail

for cmd in python3 systemctl gsettings; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
done

mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"

cat > "$HOME/.local/bin/layout_sync_host.py" <<'PYEOF'
#!/usr/bin/env python3
"""Publish GNOME host layout changes to Boxes guests over a TCP stream."""

from __future__ import annotations

import argparse
import ast
import json
import os
import socket
import subprocess
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone


DEFAULT_BIND = os.environ.get("LAYOUT_SYNC_HOST_BIND", "0.0.0.0")
DEFAULT_PORT = int(os.environ.get("LAYOUT_SYNC_HOST_PORT", "8765"))
DEFAULT_TOKEN = os.environ.get("LAYOUT_SYNC_AUTH_TOKEN", "")
DEFAULT_POLL_INTERVAL = float(os.environ.get("LAYOUT_SYNC_POLL_INTERVAL", "0.1"))


class LayoutDetectionError(RuntimeError):
    """Raised when the current layout cannot be determined."""


@dataclass(frozen=True)
class LayoutState:
    source_type: str
    source_id: str

    @property
    def layout_code(self) -> str:
        return self.source_id.split("+", 1)[0]

    def as_payload(self, hostname: str, sequence: int) -> dict[str, object]:
        now = datetime.now(timezone.utc)
        return {
            "schema_version": 1,
            "event": "layout.current",
            "sent_at": now.isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "sequence": sequence,
            "host": {
                "hostname": hostname,
                "provider": "gnome-wayland-mru",
            },
            "layout": {
                "source_type": self.source_type,
                "source_id": self.source_id,
                "layout_code": self.layout_code,
                "display_name": self.source_id,
            },
        }


def log(message: str) -> None:
    stamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{stamp}] {message}", flush=True)


def run_command(command: list[str]) -> str:
    try:
        result = subprocess.run(
            command,
            check=True,
            capture_output=True,
            text=True,
        )
    except FileNotFoundError as exc:
        raise LayoutDetectionError(f"command not found: {command[0]}") from exc
    except subprocess.CalledProcessError as exc:
        stderr = exc.stderr.strip() or exc.stdout.strip()
        raise LayoutDetectionError(
            f"command failed ({' '.join(command)}): {stderr or 'no output'}"
        ) from exc
    return result.stdout.strip()


def detect_layout() -> LayoutState:
    raw = run_command(
        ["gsettings", "get", "org.gnome.desktop.input-sources", "mru-sources"]
    )
    try:
        parsed = ast.literal_eval(raw)
    except (SyntaxError, ValueError) as exc:
        raise LayoutDetectionError(f"could not parse gsettings output: {raw}") from exc

    if not isinstance(parsed, list) or not parsed:
        raise LayoutDetectionError(f"unexpected mru-sources value: {raw}")

    current = parsed[0]
    if (
        not isinstance(current, tuple)
        or len(current) != 2
        or not all(isinstance(part, str) for part in current)
    ):
        raise LayoutDetectionError(f"unexpected source entry: {current!r}")

    return LayoutState(source_type=current[0], source_id=current[1])


class ClientConnection:
    def __init__(self, sock: socket.socket, addr: tuple[str, int]) -> None:
        self.sock = sock
        self.addr = addr
        self.name = addr[0]
        self.file = sock.makefile("rwb")

    def read_json_line(self) -> dict[str, object] | None:
        line = self.file.readline()
        if not line:
            return None
        return json.loads(line.decode("utf-8"))

    def send_json(self, payload: dict[str, object]) -> None:
        self.file.write(json.dumps(payload, separators=(",", ":")).encode("utf-8") + b"\n")
        self.file.flush()

    def close(self) -> None:
        try:
            self.file.close()
        finally:
            self.sock.close()


class HostPublisher:
    def __init__(self, bind: str, port: int, auth_token: str, poll_interval: float) -> None:
        self.bind = bind
        self.port = port
        self.auth_token = auth_token
        self.poll_interval = poll_interval
        self.hostname = socket.gethostname()
        self.sequence = 0
        self.state: LayoutState | None = None
        self.clients: set[ClientConnection] = set()
        self.lock = threading.Lock()

    def current_payload(self) -> dict[str, object]:
        if self.state is None:
            self.state = detect_layout()
            self.sequence = 1
        return self.state.as_payload(self.hostname, self.sequence)

    def refresh_payload(self) -> dict[str, object] | None:
        current = detect_layout()
        if current != self.state:
            self.state = current
            self.sequence = 1 if self.sequence == 0 else self.sequence + 1
            payload = current.as_payload(self.hostname, self.sequence)
            log(f"layout changed source_id={current.source_id} seq={self.sequence}")
            return payload
        if self.state is None:
            self.state = current
            self.sequence = 1
            return current.as_payload(self.hostname, self.sequence)
        return None

    def authenticate(self, client: ClientConnection) -> bool:
        try:
            hello = client.read_json_line()
        except json.JSONDecodeError:
            log(f"rejected client addr={client.addr[0]} reason=invalid_json")
            return False

        if not hello or hello.get("type") != "hello":
            log(f"rejected client addr={client.addr[0]} reason=missing_hello")
            return False

        token = str(hello.get("auth_token") or "")
        if self.auth_token and token != self.auth_token:
            log(f"rejected client addr={client.addr[0]} reason=unauthorized")
            try:
                client.send_json({"type": "error", "error": "unauthorized"})
            except OSError:
                pass
            return False

        client.name = str(hello.get("guest_name") or client.addr[0])
        client.send_json({"type": "hello_ack", "ok": True})
        client.send_json(self.current_payload())
        log(f"client connected guest={client.name} addr={client.addr[0]}")
        return True

    def add_client(self, client: ClientConnection) -> None:
        with self.lock:
            self.clients.add(client)

    def remove_client(self, client: ClientConnection) -> None:
        with self.lock:
            self.clients.discard(client)
        client.close()
        log(f"client disconnected guest={client.name} addr={client.addr[0]}")

    def broadcast(self, payload: dict[str, object]) -> None:
        with self.lock:
            clients = list(self.clients)

        stale: list[ClientConnection] = []
        for client in clients:
            try:
                client.send_json(payload)
            except OSError:
                stale.append(client)

        for client in stale:
            self.remove_client(client)

    def handle_client(self, sock: socket.socket, addr: tuple[str, int]) -> None:
        client = ClientConnection(sock, addr)
        if not self.authenticate(client):
            client.close()
            return
        self.add_client(client)
        try:
            while client.file.readline():
                pass
        finally:
            self.remove_client(client)

    def watcher_loop(self) -> None:
        while True:
            try:
                payload = self.refresh_payload()
            except LayoutDetectionError as exc:
                log(f"layout detection failed detail={exc}")
                time.sleep(self.poll_interval)
                continue

            if payload is not None:
                self.broadcast(payload)
            time.sleep(self.poll_interval)

    def serve(self) -> None:
        self.current_payload()
        threading.Thread(target=self.watcher_loop, daemon=True).start()
        with socket.create_server((self.bind, self.port)) as server:
            log(f"listening bind={self.bind} port={self.port}")
            while True:
                sock, addr = server.accept()
                threading.Thread(
                    target=self.handle_client,
                    args=(sock, addr),
                    daemon=True,
                ).start()


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Push GNOME host layout changes to Boxes guests over TCP."
    )
    parser.add_argument("--bind", default=DEFAULT_BIND, help="Bind address.")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help="Bind port.")
    parser.add_argument("--auth-token", default=DEFAULT_TOKEN, help="Shared guest token.")
    parser.add_argument(
        "--poll-interval",
        type=float,
        default=DEFAULT_POLL_INTERVAL,
        help="Seconds between host layout checks.",
    )
    return parser


def main() -> int:
    args = build_arg_parser().parse_args()
    HostPublisher(
        bind=args.bind,
        port=args.port,
        auth_token=args.auth_token,
        poll_interval=args.poll_interval,
    ).serve()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF

chmod 0755 "$HOME/.local/bin/layout_sync_host.py"

cat > "$HOME/.config/systemd/user/layout-sync-host.service" <<'SVCEOF'
[Unit]
Description=GNOME host keyboard layout sync publisher
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=%h/.config/layout-sync-host.env
ExecStart=/usr/bin/python3 %h/.local/bin/layout_sync_host.py --bind ${LAYOUT_SYNC_HOST_BIND} --port ${LAYOUT_SYNC_HOST_PORT} --auth-token ${LAYOUT_SYNC_AUTH_TOKEN} --poll-interval ${LAYOUT_SYNC_POLL_INTERVAL}
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
SVCEOF

if [[ ! -f "$HOME/.config/layout-sync-host.env" ]]; then
  cat > "$HOME/.config/layout-sync-host.env" <<'ENVEOF'
LAYOUT_SYNC_HOST_BIND=0.0.0.0
LAYOUT_SYNC_HOST_PORT=8765
LAYOUT_SYNC_POLL_INTERVAL=0.1
LAYOUT_SYNC_AUTH_TOKEN=change-me
ENVEOF
fi

systemctl --user daemon-reload
systemctl --user disable --now layout-sync-host.service >/dev/null 2>&1 || true
systemctl --user enable --now layout-sync-host.service

sleep 1
if ! systemctl --user is-active --quiet layout-sync-host.service; then
  echo "Host service failed to start." >&2
  journalctl --user -u layout-sync-host.service -n 50 --no-pager >&2 || true
  exit 1
fi

echo "Host layout sync installed and started."
echo "Config: $HOME/.config/layout-sync-host.env"
echo "Logs: journalctl --user -u layout-sync-host.service -f"
