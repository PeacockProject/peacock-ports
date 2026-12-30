#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
ROOT=$(mktemp -d)
export ROOT
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/proc/self"
bp_log() { :; }
bp_progress() { :; }
bp_fail() { echo "$*" >&2; exit 1; }
run_in_target() {
    printf '%s\n' "$*" >> "$ROOT/commands"
}
BP_DESKTOP_ID=plasma-mobile
BP_DESKTOP_LABEL=Plasma
BP_DM_SERVICE=sddm
( . ./blueprints/debian/desktop.sh )
grep -qx 'systemctl mask console-getty.service' "$ROOT/commands"
grep -qx 'systemctl enable sddm.service' "$ROOT/commands"
: > "$ROOT/commands"
BP_DM_SERVICE=
( . ./blueprints/debian/desktop.sh )
if grep -q console-getty "$ROOT/commands"; then exit 1; fi
