#!/usr/bin/env bash
set -euo pipefail

if ! command -v systemctl >/dev/null 2>&1; then
  echo "Missing required command: systemctl" >&2
  exit 1
fi

systemctl --user disable --now layout-sync-guest.service >/dev/null 2>&1 || true
systemctl --user disable --now layout-sync-guest-gnome.service >/dev/null 2>&1 || true
systemctl --user daemon-reload

if command -v gnome-extensions >/dev/null 2>&1; then
  gnome-extensions disable layout-sync@local >/dev/null 2>&1 || true
fi

rm -f "$HOME/.config/systemd/user/layout-sync-guest.service"
rm -f "$HOME/.config/systemd/user/layout-sync-guest-gnome.service"
rm -f "$HOME/.local/bin/layout_sync_guest_gnome.py"
rm -f "$HOME/.config/layout-sync-guest.env"
rm -rf "$HOME/.local/share/gnome-shell/extensions/layout-sync@local"

echo "Guest layout sync uninstalled."
