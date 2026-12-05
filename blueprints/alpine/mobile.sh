#!/bin/sh
# PeacockOS mobile stage: add the flavor's native package repo + signing key,
# install the Peacock mobile helpers, and configure the selected mobile session.
#
# The repo/key come from the signed [native] table in configure.toml, which
# the runner exports as $BP_NATIVE_*. Local testing can override:
#   PEACOCK_NATIVE_REPO        channel root URL (default <repo_base>/<channel>)
#   PEACOCK_NATIVE_ARCH_REPO   arch repo URL (default <repo>/<arch>)
#   PEACOCK_NATIVE_KEY         local public key file
#   PEACOCK_NATIVE_KEY_URL     key download URL
#   PEACOCK_FLAVOR             flavor when BP_NATIVE_REPO_BASE is unset
#
# Provided by the runner: $ANS_desktop $ANS_dm $ANS_user, $ROOT,
# run_in_target, bp_log/bp_progress/bp_fail.
set -u

case "${ANS_desktop:-none}" in
	Phosh)           de=phosh ;;
	"Plasma Mobile") de=plasma-mobile ;;
	"GNOME Mobile")  de=gnome-mobile ;;
	Sway)            de=sway ;;
	*) bp_log "no mobile desktop selected — skipping the mobile stage"; exit 0 ;;
esac

bp_repo_base=${BP_NATIVE_REPO_BASE:-}
flavor=${PEACOCK_FLAVOR:-${bp_repo_base##*/}}
[ -n "$flavor" ] || bp_fail "cannot determine the flavor for the native repo"

repo_base=${PEACOCK_NATIVE_REPO_BASE:-${bp_repo_base:-https://genmirror.peacockos.org/native/$flavor}}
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
	arch)            arch=$(run_in_target uname -m 2>/dev/null || true) ;;
	alpine)          arch=$(run_in_target apk --print-arch 2>/dev/null || true) ;;
	debian|kali)     arch=$(run_in_target dpkg --print-architecture 2>/dev/null || true) ;;
	opensuse|fedora) arch=$(run_in_target rpm --eval '%{_arch}' 2>/dev/null || true) ;;
	void)            arch=$(run_in_target xbps-uhelper arch 2>/dev/null || true) ;;
esac
if [ -z "$arch" ]; then
	machine=$(run_in_target uname -m 2>/dev/null || uname -m)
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
	conf="$ROOT/etc/pacman.conf"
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
		key_dst="$ROOT/etc/pacman.d/peacock-native.gpg"
		mkdir -p "${key_dst%/*}"
		cp "$key_tmp" "$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$key_dst"
		if [ ! -d "$ROOT/etc/pacman.d/gnupg" ]; then
			run_in_target pacman-key --init >/dev/null 2>&1 || bp_fail "pacman-key --init failed"
			run_in_target pacman-key --populate archlinuxarm >/dev/null 2>&1 || true
		fi
		# Read the key with pacman's own keyring so the caller's HOME does
		# not matter (a chroot may not have the invoking user's home).
		fpr=$(run_in_target gpg --homedir /etc/pacman.d/gnupg --with-colons \
			--import-options show-only --import /etc/pacman.d/peacock-native.gpg 2>/dev/null |
			awk -F: '/^fpr:/ {print $10; exit}')
		[ -n "$fpr" ] || bp_fail "could not read the native key fingerprint"
		run_in_target pacman-key --add /etc/pacman.d/peacock-native.gpg >/dev/null 2>&1 || bp_fail "pacman-key --add failed"
		run_in_target pacman-key --lsign-key "$fpr" >/dev/null 2>&1 || bp_fail "pacman-key --lsign-key failed"
	fi
}

configure_repo_alpine() {
	[ -d "$ROOT/etc/apk" ] || bp_fail "no /etc/apk in the flavor"
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$ROOT/etc/apk/keys"
		cp "$key_tmp" "$ROOT/etc/apk/keys/$key_name" || bp_fail "could not install the native key"
		chmod 0644 "$ROOT/etc/apk/keys/$key_name"
	fi
	repos="$ROOT/etc/apk/repositories"
	touch "$repos" || bp_fail "could not create $repos"
	# abuild publishes an arch tree plus a sibling noarch tree, and apk
	# appends /<arch> or /noarch to the repository URL itself. Point apk at
	# the channel root, not at the arch directory.
	if ! grep -qxF "$repo" "$repos"; then
		printf '%s\n' "$repo" >> "$repos" || bp_fail "could not add the native repo"
	fi
}

configure_repo_debian() {
	key_dst=/etc/apt/keyrings/$key_name
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$ROOT/etc/apt/keyrings"
		cp "$key_tmp" "$ROOT$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$ROOT$key_dst"
	fi
	mkdir -p "$ROOT/etc/apt/sources.list.d"
	if [ "$key_ok" -eq 1 ]; then
		printf 'deb [signed-by=%s] %s/ ./\n' "$key_dst" "$arch_repo" \
			> "$ROOT/etc/apt/sources.list.d/peacock-native.list"
	else
		bp_log "warning: native key missing; trusting the repo over HTTPS only"
		printf 'deb [trusted=yes] %s/ ./\n' "$arch_repo" \
			> "$ROOT/etc/apt/sources.list.d/peacock-native.list"
	fi
}

configure_repo_rpm() {
	key_dst=/etc/pki/rpm-gpg/$key_name
	if [ "$key_ok" -eq 1 ]; then
		mkdir -p "$ROOT/etc/pki/rpm-gpg"
		cp "$key_tmp" "$ROOT$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$ROOT$key_dst"
		run_in_target rpm --import "$key_dst" >/dev/null 2>&1 || bp_log "warning: rpm --import failed"
	fi
	dir=/etc/yum.repos.d
	[ "$flavor" = opensuse ] && dir=/etc/zypp/repos.d
	mkdir -p "$ROOT$dir"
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
	} > "$ROOT$dir/peacock-native.repo"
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
		mkdir -p "$ROOT/var/db/xbps/keys"
		cp "$key_tmp" "$ROOT/var/db/xbps/keys/$key_dst" || bp_fail "could not install the native key"
		chmod 0644 "$ROOT/var/db/xbps/keys/$key_dst"
		bp_log "installed the xbps key as $key_dst"
	else
		# xbps refuses unsigned remote repositories; unlike apt or pacman
		# there is no HTTPS-only trust mode, so the key is mandatory.
		bp_fail "the Void native repo requires a signing key (peacock-native.plist)"
	fi
	mkdir -p "$ROOT/etc/xbps.d"
	printf 'repository=%s\n' "$arch_repo" > "$ROOT/etc/xbps.d/10-peacock-native.conf"
}

case $flavor in
	arch)            configure_repo_arch ;;
	alpine)          configure_repo_alpine ;;
	debian|kali)     configure_repo_debian ;;
	opensuse|fedora) configure_repo_rpm ;;
	void)            configure_repo_void ;;
	*)               bp_fail "unsupported native flavor: $flavor" ;;
esac
bp_progress 50

install_helpers() {
	pkgs="peacock-mobile-de peacock-mobile-autologin peacock-mobile-lockscreen"
	case $flavor in
		arch)
			# A full -Syu (not -Sy + -S) avoids a partial upgrade when the
			# desktop stage has not just refreshed the system.
			run_in_target pacman -Syu --noconfirm || return 1
			# shellcheck disable=SC2086
			run_in_target pacman -S --noconfirm --needed $pkgs
			;;
		alpine)
			if [ "$key_ok" -eq 1 ]; then
				run_in_target apk add --no-cache $pkgs
			else
				run_in_target apk add --no-cache --allow-untrusted $pkgs
			fi
			;;
		debian|kali)
			run_in_target env DEBIAN_FRONTEND=noninteractive apt-get update &&
				run_in_target env DEBIAN_FRONTEND=noninteractive \
					apt-get install -y --no-install-recommends $pkgs
			;;
		opensuse)
			run_in_target zypper -n install -y $pkgs
			;;
		fedora)
			run_in_target dnf install -y $pkgs
			;;
		void)
			run_in_target xbps-install -S -y $pkgs
			;;
		*)
			return 1
			;;
	esac
}

if install_helpers; then
	bp_progress 80
	mkdir -p "$ROOT/etc/peacock"
	{
		printf '%s\n' "# PeacockOS mobile session selection."
		printf 'DE=%s\n' "$de"
		if [ -n "${ANS_user:-}" ]; then
			printf 'USER=%s\n' "$ANS_user"
		fi
		printf '%s\n' "AUTOLOGIN=1"
	} > "$ROOT/etc/peacock/mobile.conf"
	chmod 0644 "$ROOT/etc/peacock/mobile.conf"

	if run_in_target peacock-mobile-de set "$de" >/dev/null 2>&1; then
		bp_log "mobile desktop -> $de"
	else
		bp_log "warning: could not record the mobile desktop"
	fi
	# Apply even when ANS_dm is "none": the GNOME packages can pull GDM in,
	# and the helper only writes a config for a display manager it finds.
	if run_in_target peacock-mobile-autologin --apply; then
		bp_log "autologin configured for ${ANS_user:-the first user}"
	else
		bp_log "warning: could not configure autologin"
	fi
else
	bp_log "warning: mobile helper packages could not be installed; the desktop still boots, but autologin and lock helpers are unavailable"
fi
bp_progress 100
