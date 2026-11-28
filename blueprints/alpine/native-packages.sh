#!/bin/sh
# Alpine native L2 packages: add the Peacock apk repo + public key, then install
# the packages selected in flavors/alpine/native-packages.toml with apk.
#
# Two phases:
#   install (PRP): $ANS_target is the target root, $ROOT is the Peacock base.
#                  Address the flavor by path; chroot only if PRP has one.
#   oobe (first boot): $ROOT is the flavor root; run_in_target is chroot "$ROOT".
#
# The repo/key config comes from the signed [native] table in install.toml /
# configure.toml (exported as $BP_NATIVE_*). The package lists mirror
# flavors/alpine/native-packages.toml; tests/native_blueprint_test.py keeps
# them in sync.
set -u

# Keep these in sync with flavors/alpine/native-packages.toml.
BASE_PACKAGES=""
DESKTOP_PACKAGES="peacock-sddm-theme-peacock-phone"

repo_base="${PEACOCK_NATIVE_REPO_BASE:-${BP_NATIVE_REPO_BASE:-https://genmirror.peacockos.org/native/alpine}}"
channel="${PEACOCK_NATIVE_CHANNEL:-${BP_NATIVE_CHANNEL:-stable}}"
key_name="${PEACOCK_NATIVE_KEY_NAME:-${BP_NATIVE_KEY_NAME:-peacock-native.rsa.pub}}"
key_sha256="${PEACOCK_NATIVE_KEY_SHA256:-${BP_NATIVE_KEY_SHA256:-}}"

if [ -n "${ANS_target:-}" ]; then
	root="$ANS_target/flavors/$ANS_flavor"
	arch="${ANS_arch:-}"
	install_phase=1
	packages="$BASE_PACKAGES"
else
	root="$ROOT"
	install_phase=0
	# The OOBE has no $ANS_arch; ask the flavor's own apk, then fall back to uname.
	arch="$(run_in_target apk --print-arch 2>/dev/null || true)"
	if [ -z "$arch" ]; then
		case "$(uname -m)" in
			aarch64|arm64) arch=aarch64 ;;
			armv7l|armv7)  arch=armv7 ;;
			x86_64|amd64)  arch=x86_64 ;;
			*)             arch="$(uname -m)" ;;
		esac
	fi
	packages="$BASE_PACKAGES"
	if [ "${ANS_desktop:-none}" != "none" ]; then
		packages="$packages $DESKTOP_PACKAGES"
	fi
fi

# Trim whitespace left by the empty base group.
packages="$(printf '%s' "$packages" | tr '\n' ' ' | sed 's/^ *//;s/ *$//')"

bp_progress 5
if [ -z "$arch" ]; then
	if [ "$install_phase" -eq 1 ]; then
		bp_log "WARN: no arch; deferring native packages to the OOBE"
		exit 0
	fi
	bp_fail "cannot determine the flavor architecture"
fi

repo="${PEACOCK_NATIVE_REPO:-$repo_base/$arch/$channel}"
key_dst="$root/etc/apk/keys/$key_name"

install_key() {
	local_key=0
	if [ -n "${PEACOCK_NATIVE_KEY:-}" ] && [ -f "$PEACOCK_NATIVE_KEY" ]; then
		tmp="$PEACOCK_NATIVE_KEY"
		local_key=1
	else
		key_url="${PEACOCK_NATIVE_KEY_URL:-$repo/$arch/$key_name}"
		tmp="$(mktemp)" || return 1
		if command -v curl >/dev/null 2>&1; then
			curl -fsSL "$key_url" -o "$tmp" || { rm -f "$tmp"; return 1; }
		elif command -v wget >/dev/null 2>&1; then
			wget -q -O "$tmp" "$key_url" || { rm -f "$tmp"; return 1; }
		else
			rm -f "$tmp"
			return 1
		fi
	fi

	if [ -n "$key_sha256" ]; then
		actual="$(sha256sum "$tmp" | cut -d' ' -f1)"
		if [ "$actual" != "$key_sha256" ]; then
			[ "$local_key" -eq 1 ] || rm -f "$tmp"
			bp_log "ERROR: native repo key digest mismatch"
			return 1
		fi
	else
		bp_log "WARN: native repo key digest is not pinned; trusting HTTPS"
	fi

	mkdir -p "$root/etc/apk/keys" || { [ "$local_key" -eq 1 ] || rm -f "$tmp"; return 1; }
	cp "$tmp" "$key_dst" || { [ "$local_key" -eq 1 ] || rm -f "$tmp"; return 1; }
	chmod 0644 "$key_dst" || { [ "$local_key" -eq 1 ] || rm -f "$tmp"; return 1; }
	[ "$local_key" -eq 1 ] || rm -f "$tmp"
	bp_log "native repo key installed"
	return 0
}

mkdir -p "$root/etc/apk" || {
	[ "$install_phase" -eq 1 ] && { bp_log "WARN: no /etc/apk in the flavor; deferring"; exit 0; }
	bp_fail "no /etc/apk in the flavor root"
}

if ! install_key; then
	if [ "$install_phase" -eq 1 ]; then
		bp_log "WARN: native repo key unavailable; deferring native packages to the OOBE"
		exit 0
	fi
	if [ -n "$packages" ]; then
		bp_fail "could not install the native repo key"
	fi
	bp_log "WARN: native repo key unavailable (no native packages selected)"
	bp_progress 100
	exit 0
fi
bp_progress 25

repos="$root/etc/apk/repositories"
touch "$repos" || bp_fail "could not create $repos"
if ! grep -qxF "$repo" "$repos"; then
	printf '%s\n' "$repo" >> "$repos" || bp_fail "could not add the native repo"
fi
bp_log "native repo -> $repo"
bp_progress 45

if [ -z "$packages" ]; then
	bp_log "no native packages selected for this phase; repo/key are in place"
	bp_progress 100
	exit 0
fi

if [ "$install_phase" -eq 1 ]; then
	# PRP's busybox may not expose a chroot symlink. Mount the pseudo-fs apk
	# needs, try the install, and always tear the mounts down.
	CH=""
	if command -v chroot >/dev/null 2>&1; then
		CH="chroot"
	elif command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx chroot; then
		CH="busybox chroot"
	fi
	if [ -z "$CH" ]; then
		bp_log "WARN: no chroot here; deferring native package install to the OOBE"
		bp_progress 100
		exit 0
	fi

	mounted=""
	for m in proc sys dev; do
		mkdir -p "$root/$m" 2>/dev/null || true
		case "$m" in
			proc) mount -t proc proc "$root/$m" 2>/dev/null && mounted="$mounted $root/$m" ;;
			sys)  mount -t sysfs sysfs "$root/$m" 2>/dev/null && mounted="$mounted $root/$m" ;;
			dev)  mount -o bind /dev "$root/$m" 2>/dev/null && mounted="$mounted $root/$m" ;;
		esac
	done

	# shellcheck disable=SC2086
	if $CH "$root" /sbin/apk add --no-cache $packages; then
		bp_log "native packages installed: $packages"
	else
		bp_log "WARN: apk add failed; the OOBE will retry on first boot"
	fi

	for m in $mounted; do
		umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
	done
	bp_progress 100
	exit 0
fi

# shellcheck disable=SC2086
run_in_target apk add --no-cache $packages || bp_fail "apk add of native packages failed (network?)"
for pkg in $packages; do
	run_in_target apk info -e "$pkg" >/dev/null 2>&1 \
		|| bp_fail "apk reported success but $pkg is not installed"
done
bp_log "native packages installed: $packages"
bp_progress 100
