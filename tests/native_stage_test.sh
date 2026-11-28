#!/bin/sh
# Exercise blueprints/alpine/native-packages.sh without root.
#
#   OOBE:      repo + key are provisioned, the digest is checked, and the
#              desktop group is installed; a bad digest is fatal.
#   console:   repo + key are provisioned, but no package install is attempted.
#   install:   repo + key are provisioned; the empty base group installs nothing.
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/blueprints/alpine/native-packages.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'native_stage_test: %s\n' "$*" >&2; exit 1; }

BIN="$TMP/bin"
mkdir -p "$BIN"
APK_LOG="$TMP/apk.log"
: > "$APK_LOG"
cat > "$BIN/apk" <<'EOF'
#!/bin/sh
case "$1" in
  --print-arch) echo aarch64 ;;
  add) echo "$@" >> "$APK_LOG" ;;
  info) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$BIN/apk"
PATH="$BIN:$PATH"
export PATH APK_LOG

KEY="$TMP/peacock-native.rsa.pub"
printf 'test key\n' > "$KEY"
KEY_SHA256="$(sha256sum "$KEY" | cut -d' ' -f1)"
REPO="https://example.invalid/native/alpine/stable"

bp_log() { printf 'LOG %s\n' "$*"; }
bp_progress() { :; }
bp_fail() { printf 'ERROR %s\n' "$*" >&2; exit 1; }
run_in_target() { "$@"; }

# --- OOBE: desktop selected ------------------------------------------------
ROOT="$TMP/oobe-root"
mkdir -p "$ROOT/etc/apk"
(
	ROOT="$ROOT"
	ANS_desktop=XFCE
	PEACOCK_NATIVE_REPO="$REPO"
	PEACOCK_NATIVE_KEY="$KEY"
	PEACOCK_NATIVE_KEY_SHA256="$KEY_SHA256"
	. "$SCRIPT"
)
grep -qxF "$REPO" "$ROOT/etc/apk/repositories" \
	|| fail "OOBE did not add the native repo"
test -f "$ROOT/etc/apk/keys/peacock-native.rsa.pub" \
	|| fail "OOBE did not install the native key"
grep -q "add --no-cache peacock-sddm-theme-peacock-phone" "$APK_LOG" \
	|| fail "OOBE did not install the desktop group"

# --- OOBE: a key digest mismatch is fatal ----------------------------------
ROOT="$TMP/bad-key-root"
mkdir -p "$ROOT/etc/apk"
if (
	ROOT="$ROOT"
	ANS_desktop=XFCE
	PEACOCK_NATIVE_REPO="$REPO"
	PEACOCK_NATIVE_KEY="$KEY"
	PEACOCK_NATIVE_KEY_SHA256="0000000000000000000000000000000000000000000000000000000000000000"
	. "$SCRIPT"
); then
	fail "OOBE accepted a key with the wrong digest"
fi
test ! -e "$ROOT/etc/apk/keys/peacock-native.rsa.pub" \
	|| fail "OOBE installed a key with the wrong digest"

# --- OOBE: console only, and the default <repo_base>/<channel> URL ---------
: > "$APK_LOG"
ROOT="$TMP/console-root"
mkdir -p "$ROOT/etc/apk"
(
	ROOT="$ROOT"
	ANS_desktop=none
	PEACOCK_NATIVE_REPO_BASE="${REPO%/stable}"
	PEACOCK_NATIVE_CHANNEL=stable
	PEACOCK_NATIVE_KEY="$KEY"
	. "$SCRIPT"
)
grep -qxF "$REPO" "$ROOT/etc/apk/repositories" \
	|| fail "console OOBE did not add the native repo"
test -s "$APK_LOG" \
	&& fail "console OOBE installed a package"

# --- install phase: provision; the empty base group installs nothing -------
: > "$APK_LOG"
TARGET="$TMP/target"
ROOT="$TARGET/flavors/alpine"
mkdir -p "$ROOT/etc/apk"
(
	ANS_target="$TARGET"
	ANS_flavor=alpine
	ANS_arch=aarch64
	unset ROOT
	PEACOCK_NATIVE_REPO="$REPO"
	PEACOCK_NATIVE_KEY="$KEY"
	. "$SCRIPT"
)
grep -qxF "$REPO" "$ROOT/etc/apk/repositories" \
	|| fail "install phase did not add the native repo"
test -f "$ROOT/etc/apk/keys/peacock-native.rsa.pub" \
	|| fail "install phase did not install the native key"

printf 'native_stage_test: OK\n'
