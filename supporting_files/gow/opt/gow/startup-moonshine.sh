#!/bin/bash

# Moonshine target startup: headless streaming host. No X/gamescope/sway —
# the moonshine daemon composites each stream itself. The store-generated
# config (installed at /opt/gow/moonshine-config.toml by the image build)
# makes Pegasus the streamable application; Pegasus in turn launches the
# emulators from /ROMs.

set -e
source /opt/gow/bash-lib/utils.sh

# Session runtime dir + D-Bus: the pieces a systemd user session would
# normally provide (mirrors upstream nix/module.nix environment).
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
mkdir -p "$XDG_RUNTIME_DIR"
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then
  dbus-daemon --session --address="unix:path=$XDG_RUNTIME_DIR/bus" --fork || true
  export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
fi

# Seed the mutable copy of the store config; -n keeps user edits on restart.
mkdir -p "$HOME/.config/moonshine"
cp -n /opt/gow/moonshine-config.toml "$HOME/.config/moonshine/config.toml"

gow_log "[Moonshine] starting streaming daemon (Pegasus application)"
exec moonshine "$HOME/.config/moonshine/config.toml"