#!/bin/sh
# PeacockOS native repo stage: add the flavor's signed native package repo and
# its public key to the installed flavor.
#
# This runs in both blueprint phases:
#   - OOBE (configure.toml): $ROOT is the flavor root.
#   - PRP install (install.toml): $ROOT is the target mount, so the flavor
#     root is $ANS_target/flavors/$ANS_flavor.
#
# The repo/key come from the signed [native] table, which the runner exports
# as $BP_NATIVE_*. Local testing can override:
#   PEACOCK_NATIVE_REPO        channel root URL (default <repo_base>/<channel>)
#   PEACOCK_NATIVE_ARCH_REPO   arch repo URL (default <repo>/<arch>)
#   PEACOCK_NATIVE_KEY         local public key file
#   PEACOCK_NATIVE_KEY_URL     key download URL
#   PEACOCK_FLAVOR             flavor when BP_NATIVE_REPO_BASE is unset
set -u

bp_repo_base=${BP_NATIVE_REPO_BASE:-}
bp_repo_base=${bp_repo_base%/}
# Prefer the signed blueprint's repo_base over ANS_flavor: in OOBE the answer
# store may still name the previous flavor, while repo_base always comes from
# the configure.toml/install.toml that is actually being applied.
flavor=${PEACOCK_FLAVOR:-${bp_repo_base##*/}}
[ -n "$flavor" ] || flavor=${ANS_flavor:-}
[ -n "$flavor" ] || bp_fail "cannot determine the flavor for the native repo"

flavor_root=${ROOT:-}
if [ -n "${ANS_target:-}" ] && [ -n "${ANS_flavor:-}" ] &&
   [ -d "$ANS_target/flavors/$ANS_flavor" ]; then
	flavor_root="$ANS_target/flavors/$ANS_flavor"
fi
[ -n "$flavor_root" ] && [ -d "$flavor_root" ] ||
	bp_fail "cannot locate the flavor root for the native repo"

# The runner's run_in_target always chroots $ROOT, which in the install phase
# is the Peacock base (the target mount), not the flavor. Chroot into the
# flavor root explicitly instead. PRP's initramfs busybox may expose chroot
# only as an applet, so fall back to `busybox chroot` when there is no symlink.
flavor_path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if command -v chroot >/dev/null 2>&1; then
	run_in_flavor() { PATH=$flavor_path chroot "$flavor_root" "$@"; }
else
	bb=
	if command -v busybox >/dev/null 2>&1; then
		bb=$(command -v busybox)
	elif [ -x /sbin/busybox ]; then
		bb=/sbin/busybox
	fi
	if [ -n "$bb" ] && "$bb" --list 2>/dev/null | grep -qx chroot; then
		run_in_flavor() { PATH=$flavor_path "$bb" chroot "$flavor_root" "$@"; }
	else
		run_in_flavor() { return 127; }
	fi
fi
have_chroot=0
run_in_flavor true >/dev/null 2>&1 && have_chroot=1

repo_base=${PEACOCK_NATIVE_REPO_BASE:-${bp_repo_base:-https://genmirror.peacockos.org/native/$flavor}}
repo_base=${repo_base%/}
channel=${PEACOCK_NATIVE_CHANNEL:-${BP_NATIVE_CHANNEL:-edge}}
key_name=${PEACOCK_NATIVE_KEY_NAME:-${BP_NATIVE_KEY_NAME:-}}
key_sha256=${PEACOCK_NATIVE_KEY_SHA256:-${BP_NATIVE_KEY_SHA256:-}}

if [ -z "$key_name" ]; then
	case $flavor in
		arch)            key_name=peacock-native.gpg ;;
		alpine)          key_name=peacock-native.rsa.pub ;;
		debian|kali)     key_name=peacock-native.asc ;;
		opensuse|fedora) key_name=RPM-GPG-KEY-peacock-native ;;
		void)            key_name=peacock-native.plist ;;
	esac
fi

bp_progress 10

# Package-manager architecture spelling, with a uname fallback for a flavor
# whose own tool is not answering yet.
arch=
case $flavor in
	arch)            arch=$(run_in_flavor uname -m 2>/dev/null || true) ;;
	alpine)          arch=$(run_in_flavor apk --print-arch 2>/dev/null || true) ;;
	debian|kali)     arch=$(run_in_flavor dpkg --print-architecture 2>/dev/null || true) ;;
	opensuse|fedora) arch=$(run_in_flavor rpm --eval '%{_arch}' 2>/dev/null || true) ;;
	void)            arch=$(run_in_flavor xbps-uhelper arch 2>/dev/null || true) ;;
esac
if [ -z "$arch" ]; then
	machine=$(run_in_flavor uname -m 2>/dev/null || uname -m)
	case $machine in
		aarch64|arm64)            arch=aarch64 ;;
		armv7l|armv7|armv7h|armhf) arch=armv7 ;;
		x86_64|amd64)             arch=x86_64 ;;
		*)                        arch=$machine ;;
	esac
	case $flavor in
		arch)            [ "$arch" = armv7 ] && arch=armv7h ;;
		debian|kali)
			case $arch in
				aarch64) arch=arm64 ;;
				armv7)   arch=armhf ;;
				x86_64)  arch=amd64 ;;
			esac
			;;
		opensuse|fedora) [ "$arch" = armv7 ] && arch=armv7hl ;;
	esac
fi
[ -n "$arch" ] || bp_fail "cannot determine the flavor architecture"

repo=${PEACOCK_NATIVE_REPO:-$repo_base/$channel}
arch_repo=${PEACOCK_NATIVE_ARCH_REPO:-$repo/$arch}

fetch_url() {
	_url=$1 _out=$2
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL "$_url" -o "$_out"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O "$_out" "$_url"
	elif command -v busybox >/dev/null 2>&1; then
		busybox wget -q -O "$_out" "$_url"
	else
		return 1
	fi
}

# xbps stores a repository key as <OpenSSH MD5 fingerprint>.plist, not under
# the name it was published with. Compute that fingerprint from the key so a
# published peacock-native.plist lands where xbps will actually look for it.
# The algorithm is xbps_pubkey2fp(): MD5 over the SSH wire encoding
# (string "ssh-rsa", mpint e, mpint n). The base has openssl and od.
plist_fingerprint() {
	_key=$1
	_pem=$(mktemp 2>/dev/null || printf '/tmp/peacock-native-pem.%s' "$$")
	_blob=$(mktemp 2>/dev/null || printf '/tmp/peacock-native-blob.%s' "$$")
	case $(head -n 1 "$_key" 2>/dev/null) in
		-----BEGIN*) cp "$_key" "$_pem" ;;
		*) sed -n 's/.*<data>\(.*\)<\/data>.*/\1/p' "$_key" | base64 -d > "$_pem" 2>/dev/null ;;
	esac
	if [ ! -s "$_pem" ]; then
		rm -f "$_pem" "$_blob"
		return 1
	fi
	_mod=$(openssl rsa -pubin -in "$_pem" -modulus -noout 2>/dev/null | sed 's/^Modulus=//')
	_exp=$(openssl rsa -pubin -in "$_pem" -text -noout 2>/dev/null | sed -n 's/^Exponent: [0-9]* (0x\([0-9a-fA-F]*\)).*/\1/p')
	if [ -z "$_mod" ] || [ -z "$_exp" ]; then
		rm -f "$_pem" "$_blob"
		return 1
	fi
	[ $(( ${#_exp} % 2 )) -eq 1 ] && _exp=0$_exp
	[ $(( ${#_mod} % 2 )) -eq 1 ] && _mod=0$_mod
	_hex2bin() {
		_hex=$1
		printf '%s' "$_hex" | sed 's/../& /g' | tr ' ' '\n' |
			while IFS= read -r _b; do
				[ -n "$_b" ] && printf "\\x$_b"
			done
	}
	_byte() { printf "\\$(printf '%03o' "$1")"; }
	_len4() {
		_n=$1
		_byte $(( (_n >> 24) & 255 ))
		_byte $(( (_n >> 16) & 255 ))
		_byte $(( (_n >> 8) & 255 ))
		_byte $(( _n & 255 ))
	}
	_ssh_field() {
		_hex=$1
		_first=${_hex%${_hex#??}}
		_len=$(( ${#_hex} / 2 ))
		if [ $(( 0x$_first & 0x80 )) -ne 0 ]; then
			_len4 $((_len + 1))
			_byte 0
		else
			_len4 "$_len"
		fi
		_hex2bin "$_hex"
	}
	{
		_len4 7
		printf 'ssh-rsa'
		_ssh_field "$_exp"
		_ssh_field "$_mod"
	} > "$_blob"
	_fp=$(openssl dgst -md5 -binary "$_blob" 2>/dev/null |
		od -An -tx1 | tr -d ' \n' | sed 's/../&:/g; s/:$//')
	rm -f "$_pem" "$_blob"
	[ -n "$_fp" ] && printf '%s\n' "$_fp"
}

key_tmp=
key_ok=0
if [ -n "${PEACOCK_NATIVE_KEY:-}" ] && [ -f "$PEACOCK_NATIVE_KEY" ]; then
	key_tmp=$PEACOCK_NATIVE_KEY
	key_ok=1
elif [ -n "$key_name" ]; then
	key_url=${PEACOCK_NATIVE_KEY_URL:-$arch_repo/$key_name}
	key_tmp=$(mktemp 2>/dev/null || printf '/tmp/peacock-native-key.%s' "$$")
	if fetch_url "$key_url" "$key_tmp"; then
		key_ok=1
	else
		rm -f "$key_tmp"
		key_tmp=
		bp_log "warning: native repo key unavailable at $key_url"
	fi
fi

cleanup_key() {
	if [ -n "$key_tmp" ] && [ "$key_tmp" != "${PEACOCK_NATIVE_KEY:-}" ]; then
		rm -f "$key_tmp"
	fi
}
trap cleanup_key EXIT INT TERM

if [ "$key_ok" -eq 1 ] && [ -n "$key_sha256" ]; then
	actual=$(sha256sum "$key_tmp" 2>/dev/null | awk '{print $1}')
	if [ "$actual" != "$key_sha256" ]; then
		bp_log "ERROR: native repo key digest mismatch"
		bp_fail "refusing to trust the native repo key"
	fi
fi
if [ "$key_ok" -eq 0 ] && [ -n "$key_sha256" ]; then
	bp_fail "native repo key is pinned but unavailable"
fi
bp_progress 30

configure_repo_arch() {
	conf="$flavor_root/etc/pacman.conf"
	[ -f "$conf" ] || bp_fail "no /etc/pacman.conf in the flavor"
	awk -v sec="[peacock-native]" '
		$0 == sec { skip = 1; next }
		skip && /^\[/ { skip = 0 }
		!skip { print }
	' "$conf" > "$conf.tmp" || bp_fail "could not rewrite pacman.conf"
	mv "$conf.tmp" "$conf"
	if [ "$key_ok" -eq 1 ]; then
		siglevel="SigLevel = Required DatabaseOptional"
	else
		bp_log "warning: native key missing; trusting the repo over HTTPS only"
		siglevel="SigLevel = Optional TrustAll"
	fi
	{
		printf '%s\n' "[peacock-native]"
		printf '%s\n' "$siglevel"
		printf 'Server = %s\n' "$arch_repo"
	} >> "$conf"

	if [ "$key_ok" -eq 1 ]; then
		key_dst="$flavor_root/etc/pacman.d/peacock-native.gpg"
		mkdir -p "${key_dst%/*}"
		cp "$key_tmp" "$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$key_dst"
		if [ "$have_chroot" -eq 0 ]; then
			# The key file is in place; the OOBE's native stage retries the
			# keyring import on first boot, before anything uses the repo.
			bp_log "warning: no chroot available; pacman keyring import deferred to the OOBE"
			return 0
		fi
		if [ ! -d "$flavor_root/etc/pacman.d/gnupg" ]; then
			if ! run_in_flavor pacman-key --init >/dev/null 2>&1; then
				bp_log "warning: pacman-key --init failed; the OOBE will retry the keyring import"
				return 0
			fi
			run_in_flavor pacman-key --populate archlinuxarm >/dev/null 2>&1 || true
		fi
		# Read the key with pacman's own keyring so the caller's HOME does
		# not matter (a chroot may not have the invoking user's home).
		fpr=$(run_in_flavor gpg --homedir /etc/pacman.d/gnupg --with-colons \
			--import-options show-only --import /etc/pacman.d/peacock-native.gpg 2>/dev/null |
			awk -F: '/^fpr:/ {print $10; exit}')
		if [ -z "$fpr" ]; then
			bp_log "warning: could not read the native key fingerprint; the OOBE will retry"
			return 0
		fi
		if ! run_in_flavor pacman-key --add /etc/pacman.d/peacock-native.gpg >/dev/null 2>&1; then
			bp_log "warning: pacman-key --add failed; the OOBE will retry"
			return 0
		fi
		if ! run_in_flavor pacman-key --lsign-key "$fpr" >/dev/null 2>&1; then
			bp_log "warning: pacman-key --lsign-key failed; the OOBE will retry"
			return 0
		fi
	fi
}

configure_repo_alpine() {
	[ -d "$flavor_root/etc/apk" ] || bp_fail "no /etc/apk in the flavor"
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$flavor_root/etc/apk/keys"
		cp "$key_tmp" "$flavor_root/etc/apk/keys/$key_name" || bp_fail "could not install the native key"
		chmod 0644 "$flavor_root/etc/apk/keys/$key_name"
	fi
	repos="$flavor_root/etc/apk/repositories"
	[ -e "$repos" ] || : > "$repos" || bp_fail "could not create $repos"
	if ! grep -qxF "$repo" "$repos"; then
		printf '%s\n' "$repo" >> "$repos" || bp_fail "could not add the native repo"
	fi
}

configure_repo_debian() {
	key_dst=/etc/apt/keyrings/$key_name
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$flavor_root/etc/apt/keyrings"
		cp "$key_tmp" "$flavor_root$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$flavor_root$key_dst"
	fi
	mkdir -p "$flavor_root/etc/apt/sources.list.d"
	if [ "$key_ok" -eq 1 ]; then
		printf 'deb [signed-by=%s] %s/ ./\n' "$key_dst" "$arch_repo" \
			> "$flavor_root/etc/apt/sources.list.d/peacock-native.list"
	else
		bp_log "warning: native key missing; trusting the repo over HTTPS only"
		printf 'deb [trusted=yes] %s/ ./\n' "$arch_repo" \
			> "$flavor_root/etc/apt/sources.list.d/peacock-native.list"
	fi
}

configure_repo_rpm() {
	key_dst=/etc/pki/rpm-gpg/$key_name
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$flavor_root/etc/pki/rpm-gpg"
		cp "$key_tmp" "$flavor_root$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$flavor_root$key_dst"
		run_in_flavor rpm --import "$key_dst" >/dev/null 2>&1 || bp_log "warning: rpm --import failed"
	fi
	dir=/etc/yum.repos.d
	[ "$flavor" = opensuse ] && dir=/etc/zypp/repos.d
	mkdir -p "$flavor_root$dir"
	if [ "$key_ok" -eq 1 ]; then
		gpgcheck=1
	else
		bp_log "warning: native key missing; trusting the repo over HTTPS only"
		gpgcheck=0
	fi
	{
		printf '%s\n' "[peacock-native]"
		printf '%s\n' "name=PeacockOS Native"
		printf 'baseurl=%s/\n' "$arch_repo"
		printf '%s\n' "enabled=1"
		printf 'gpgcheck=%s\n' "$gpgcheck"
		if [ "$gpgcheck" -eq 1 ]; then
			printf 'gpgkey=file://%s\n' "$key_dst"
		fi
	} > "$flavor_root$dir/peacock-native.repo"
}

configure_repo_void() {
	if [ "$key_ok" -eq 1 ]; then
		key_dst=$key_name
		case $key_dst in
			*:*) ;; # already an xbps fingerprint filename
			*)
				fp=$(plist_fingerprint "$key_tmp" 2>/dev/null || true)
				if [ -n "$fp" ]; then
					key_dst=$fp.plist
				else
					bp_log "warning: could not derive the xbps key fingerprint"
				fi
				;;
		esac
		mkdir -p "$flavor_root/var/db/xbps/keys"
		cp "$key_tmp" "$flavor_root/var/db/xbps/keys/$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$flavor_root/var/db/xbps/keys/$key_dst"
		bp_log "installed the xbps key as $key_dst"
	else
		# xbps refuses unsigned remote repositories; unlike apt or pacman
		# there is no HTTPS-only trust mode, so the key is mandatory.
		bp_fail "the Void native repo requires a signing key (peacock-native.plist)"
	fi
	mkdir -p "$flavor_root/etc/xbps.d"
	printf 'repository=%s\n' "$arch_repo" > "$flavor_root/etc/xbps.d/10-peacock-native.conf"
}

ensure_dev_null() {
	[ -e "$flavor_root/dev/null" ] && return 0
	mkdir -p "$flavor_root/dev"
	mknod -m 666 "$flavor_root/dev/null" c 1 3 2>/dev/null ||
		: > "$flavor_root/dev/null"
}
ensure_dev_null

case $flavor in
	arch)            configure_repo_arch ;;
	alpine)          configure_repo_alpine ;;
	debian|kali)     configure_repo_debian ;;
	opensuse|fedora) configure_repo_rpm ;;
	void)            configure_repo_void ;;
	*)               bp_fail "unsupported native flavor: $flavor" ;;
esac

bp_progress 60
bp_log "native repo configured for $flavor ($arch)"
bp_progress 100
