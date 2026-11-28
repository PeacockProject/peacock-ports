#!/usr/bin/env bash
# install-native-packages.sh — install a flavor's selected native L2 packages
# into an existing flavor rootfs with that flavor's own package manager.
#
# The selection is flavors/<flavor>/native-packages.toml (see
# tools/native_packages.py). This tool provisions the Peacock native repo and
# its PUBLIC key; it never signs anything. Private signing keys stay in the
# distro CI.
#
# Alpine is the first target. The client repo URL is the channel root, not the
# <arch>/ payload directory: apk appends /<arch>/ itself.
#
# Usage:
#   ./tools/install-native-packages.sh \
#       --flavor alpine --root /path/to/flavor-root --arch aarch64 \
#       --repo https://genmirror.peacockos.org/native/alpine/aarch64/stable \
#       --key /path/to/peacock-native.rsa.pub \
#       [--group base|desktop|all] [--dry-run] [--keep-repo]
#
# Local testing: --repo may be a channel-root directory (the one containing
# <arch>/APKINDEX.tar.gz). It is bind-mounted read-only into the target for
# the install and the repository line is removed afterwards unless
# --keep-repo is set.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

FLAVOR="" ROOT="" ARCH="" REPO="" KEY="" GROUP="base"
DRY_RUN=0 KEEP_REPO=0

die() { printf 'install-native-packages: %s\n' "$*" >&2; exit 1; }
log() { printf 'install-native-packages: %s\n' "$*" >&2; }

usage() {
	# Print the leading comment block after the shebang, stopping at the
	# first real statement so header edits cannot leak code into --help.
	awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
		"${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--flavor)   FLAVOR="$2"; shift 2 ;;
		--root)     ROOT="$2"; shift 2 ;;
		--arch)     ARCH="$2"; shift 2 ;;
		--repo)     REPO="$2"; shift 2 ;;
		--key)      KEY="$2"; shift 2 ;;
		--group)    GROUP="$2"; shift 2 ;;
		--dry-run)  DRY_RUN=1; shift ;;
		--keep-repo) KEEP_REPO=1; shift ;;
		-h|--help)  usage; exit 0 ;;
		*)          die "unknown arg: $1" ;;
	esac
done

[ -n "$FLAVOR" ] || die "--flavor is required"
[ -n "$ROOT" ]   || die "--root is required"
[ -n "$ARCH" ]   || die "--arch is required (aarch64|armv7h|x86_64)"
case "$GROUP" in
	base|desktop|all) ;;
	*) die "--group must be base, desktop, or all (got: $GROUP)" ;;
esac

command -v python3 >/dev/null || die "python3 is required to read the selection"

# Load the selection first. An empty selection is success: the flavor has no
# native packages yet (e.g. arch/debian), so no repo is needed.
LIST="$(mktemp)"
trap 'rm -f "$LIST"' EXIT
if ! python3 "$REPO_ROOT/tools/native_packages.py" \
	--flavor "$FLAVOR" --group "$GROUP" >"$LIST"; then
	die "could not load flavors/$FLAVOR/native-packages.toml"
fi
mapfile -t PACKAGES <"$LIST"
rm -f "$LIST"

if [ ${#PACKAGES[@]} -eq 0 ]; then
	log "no native packages selected for $FLAVOR/$GROUP; nothing to do"
	exit 0
fi

[ -n "$REPO" ] || die "--repo is required when the selection is non-empty"

# Root-owned targets need sudo; CI may already be root.
if [ "$(id -u)" -eq 0 ]; then SUDO=(); else SUDO=(sudo); fi

# --- Alpine -----------------------------------------------------------------
case "$FLAVOR" in
	alpine) ;;
	*) die "native package install for '$FLAVOR' is not implemented yet (Alpine is first)" ;;
esac

case "$ARCH" in
	aarch64)                 APK_ARCH=aarch64 ;;
	x86_64)                  APK_ARCH=x86_64 ;;
	armv7|armv7h|armhf)      APK_ARCH=armv7 ;;
	*) die "unsupported Alpine arch: $ARCH" ;;
esac

if [ -d "$REPO" ]; then
	REPO_DIR="$(cd "$REPO" && pwd)"
	REPO_URL="file:///run/peacock-native-repo"
	LOCAL_REPO=1
	case "$REPO" in
		http://*|https://*|file://*) die "--repo is both a directory and a URL: $REPO" ;;
	esac
elif [[ "$REPO" =~ ^(https?|file):// ]]; then
	REPO_URL="$REPO"
	LOCAL_REPO=0
else
	die "--repo must be a directory or an http(s):// / file:// URL (got: $REPO)"
fi

# Auto-detect the public key for a local repo: the producer copies it into the
# <arch>/ payload directory, and some test repos keep it at the channel root.
if [ -z "$KEY" ] && [ "$LOCAL_REPO" -eq 1 ]; then
	mapfile -t KEYS < <(find "$REPO_DIR" -maxdepth 2 -type f -name '*.pub' | sort)
	if [ ${#KEYS[@]} -eq 1 ]; then
		KEY="${KEYS[0]}"
	elif [ ${#KEYS[@]} -gt 1 ]; then
		die "multiple public keys in $REPO_DIR; pass --key explicitly"
	fi
fi
[ -n "$KEY" ] || die "--key is required (or put exactly one *.pub in a local repo)"

KEY_TMP=""
KEY_NAME=""
if [[ "$KEY" =~ ^https?:// ]]; then
	# Keep the published key's filename; the temp path must not become the
	# name installed under /etc/apk/keys.
	KEY_NAME="${KEY%%\?*}"
	KEY_NAME="${KEY_NAME##*/}"
	[ -n "$KEY_NAME" ] || KEY_NAME="peacock-native.rsa.pub"
	KEY_TMP="$(mktemp)"
	if command -v curl >/dev/null; then
		curl -fsSL "$KEY" -o "$KEY_TMP" || die "could not download $KEY"
	else
		wget -q -O "$KEY_TMP" "$KEY" || die "could not download $KEY"
	fi
	KEY="$KEY_TMP"
fi
[ -f "$KEY" ] || die "public key not found: $KEY"
[ -n "$KEY_NAME" ] || KEY_NAME="$(basename "$KEY")"

if [ "$DRY_RUN" -eq 1 ]; then
	printf 'flavor: %s\n' "$FLAVOR"
	printf 'group: %s\n' "$GROUP"
	printf 'packages: %s\n' "${PACKAGES[*]}"
	printf 'repo: %s\n' "$REPO_URL"
	printf 'key: %s -> /etc/apk/keys/%s\n' "$KEY" "$KEY_NAME"
	printf 'command: chroot %s /sbin/apk add --no-cache %s\n' "$ROOT" "${PACKAGES[*]}"
	exit 0
fi

[ -d "$ROOT" ] || die "root directory not found: $ROOT"
[ -d "$ROOT/etc/apk" ] || die "$ROOT does not look like an Alpine root (no /etc/apk)"

MOUNTS=()
REPO_MOUNTED=0
cleanup() {
	for m in "${MOUNTS[@]}"; do
		"${SUDO[@]}" umount "$m" 2>/dev/null || true
	done
	if [ "$REPO_MOUNTED" -eq 1 ]; then
		"${SUDO[@]}" umount "$ROOT/run/peacock-native-repo" 2>/dev/null || true
		# The mountpoint is ours and is useless in a packed rootfs; /run is
		# tmpfs at boot anyway.
		if [ "$KEEP_REPO" -eq 0 ]; then
			"${SUDO[@]}" rmdir "$ROOT/run/peacock-native-repo" 2>/dev/null || true
		fi
	fi
	if [ -n "$KEY_TMP" ]; then
		rm -f "$KEY_TMP"
	fi
}
trap cleanup EXIT

if [ "$LOCAL_REPO" -eq 1 ]; then
	"${SUDO[@]}" mkdir -p "$ROOT/run/peacock-native-repo"
	if ! mountpoint -q "$ROOT/run/peacock-native-repo"; then
		"${SUDO[@]}" mount --bind "$REPO_DIR" "$ROOT/run/peacock-native-repo"
		REPO_MOUNTED=1
	fi
fi

# apk runs inside the target; give it the pseudo-filesystems package scripts
# expect, without disturbing mounts the caller already set up.
for m in proc sys dev; do
	target="$ROOT/$m"
	"${SUDO[@]}" mkdir -p "$target"
	if mountpoint -q "$target"; then
		continue
	fi
	case "$m" in
		proc) "${SUDO[@]}" mount -t proc proc "$target" ;;
		sys)  "${SUDO[@]}" mount -t sysfs sysfs "$target" ;;
		dev)  "${SUDO[@]}" mount --bind /dev "$target" ;;
	esac
	MOUNTS+=("$target")
done

# Remote repos need DNS. Copy the host resolver only when the target has none;
# never write through a dangling /run symlink.
if [ "$LOCAL_REPO" -eq 0 ] && [ ! -s "$ROOT/etc/resolv.conf" ]; then
	[ -L "$ROOT/etc/resolv.conf" ] && "${SUDO[@]}" rm -f "$ROOT/etc/resolv.conf"
	"${SUDO[@]}" cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || true
fi

"${SUDO[@]}" mkdir -p "$ROOT/etc/apk/keys"
"${SUDO[@]}" install -m 0644 "$KEY" "$ROOT/etc/apk/keys/$KEY_NAME"

REPOS="$ROOT/etc/apk/repositories"
"${SUDO[@]}" touch "$REPOS"
if ! "${SUDO[@]}" grep -qxF "$REPO_URL" "$REPOS"; then
	printf '%s\n' "$REPO_URL" | "${SUDO[@]}" tee -a "$REPOS" >/dev/null
fi

APK=""
for candidate in /sbin/apk /usr/bin/apk /bin/apk; do
	if "${SUDO[@]}" test -x "$ROOT$candidate"; then
		APK="$candidate"
		break
	fi
done
[ -n "$APK" ] || die "no apk binary inside $ROOT"

log "installing ${PACKAGES[*]} into $ROOT ($FLAVOR/$GROUP)"
"${SUDO[@]}" chroot "$ROOT" "$APK" add --no-cache "${PACKAGES[@]}"

for pkg in "${PACKAGES[@]}"; do
	"${SUDO[@]}" chroot "$ROOT" "$APK" info -e "$pkg" >/dev/null \
		|| die "apk reported success but $pkg is not installed"
done
log "installed: ${PACKAGES[*]}"

# A local repo is a build-time convenience; don't leave a dangling file:// URL
# in a rootfs that will be packed and booted elsewhere.
if [ "$LOCAL_REPO" -eq 1 ] && [ "$KEEP_REPO" -eq 0 ]; then
	FILTERED="$(mktemp)"
	"${SUDO[@]}" grep -vxF "$REPO_URL" "$REPOS" >"$FILTERED" || true
	"${SUDO[@]}" cp "$FILTERED" "$REPOS"
	rm -f "$FILTERED"
fi
