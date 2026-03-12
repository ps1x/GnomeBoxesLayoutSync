#!/usr/bin/env bash
set -euo pipefail

if ! command -v systemctl >/dev/null 2>&1; then
  echo "Missing required command: systemctl" >&2
  exit 1
fi

systemctl --user disable --now layout-sync-host.service >/dev/null 2>&1 || true
systemctl --user daemon-reload

rm -f "$HOME/.config/systemd/user/layout-sync-host.service"
rm -f "$HOME/.local/bin/layout_sync_host.py"
rm -f "$HOME/.config/layout-sync-host.env"

echo "Host layout sync uninstalled."
