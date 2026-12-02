#!/usr/bin/env bash
# bootstrap-toolchain.sh — one-time native host bootstrap for PeacockOS.
#
# Builds the initial toolchain packages with the host C/C++ compiler, signs
# each one with the NORMAL genmirror package key, publishes it into a local
# feather repository, and installs it into a seed tree with ftr. The seed is
# plain PeacockOS: ftr owns its package database and every package has already
# passed signature verification before it is installed.
#
# This is an operator runbook, not a build stage. It runs only on a native host
# of the target architecture and never uses sudo, chroot, mount, a distro
# package manager, a distro rootfs, or a bootstrap signing key. Once the
# packages are published they are ordinary packages in the normal repository.
#
# Default package set (toolchain core, Appendix B rows 1-5, 9, and the
# static ftr needed to assemble a rootfs):
#   linux-headers-<pin>, linux-headers, binutils, glibc,
#   gmp mpfr mpc isl zstd, gcc, musl-cross-<arch>, feather
#
# `--full` adds the Appendix B publication set (rows 6-8 and 10). Those ports
# must exist before the run starts; the script lists any that are missing.
#
# Usage:
#   ./tools/bootstrap-toolchain.sh [options]
#
# Options:
#   --root DIR          Bootstrap root (default $BOOTSTRAP_ROOT or
#                       /var/tmp/peacock-bootstrap); --work is an alias
#   --arch ARCH         Target arch (default: the host's native arch)
#   --jobs N            Parallel build jobs (default: nproc)
#   --sign-key PATH     Normal genmirror package secret key
#                       (default $GENMIRROR_SEC or
#                       ~/.local/var/peacock/genmirror-keys/genmirror.sec)
#   --pubkey PATH       Matching public key (default: <sign-key without .sec>.pub)
#   --source-dir DIR    Copy matching source archives from DIR into the
#                       peacock source cache before building
#   --package NAME      Add one package; may be repeated. Overrides the
#                       default package set.
#   --packages LIST     Comma/space separated package names; overrides the
#                       default set.
#   --from NAME         Resume at NAME within the selected package order
#   --full              Use the full Appendix B publication set
#   --force             Rebuild packages that are already installed
#   --dry-run           Validate the host, show the plan, and exit
#   -h, --help          Show this help
#
# Environment:
#   BOOTSTRAP_ROOT, GENMIRROR_SEC, GENMIRROR_PUB, PEACOCK_JOBS,
#   PEACOCK_PORTS_DIR, CC, CXX
#
# The signing key never enters the seed, the repository directory, or any
# build sandbox. Packages are signed after the build, before installation.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_ROOT="$(cd "$REPO_ROOT/.." && pwd)"

ROOT="${BOOTSTRAP_ROOT:-/var/tmp/peacock-bootstrap}"
ARCH=""
JOBS="${PEACOCK_JOBS:-$(nproc 2>/dev/null || printf 1)}"
SIGN_KEY="${GENMIRROR_SEC:-$HOME/.local/var/peacock/genmirror-keys/genmirror.sec}"
PUBKEY="${GENMIRROR_PUB:-}"
SOURCE_DIR=""
PACKAGE_ARGS=()
FROM=""
FULL=0
FORCE=0
DRY_RUN=0

die() { printf 'bootstrap-toolchain: %s\n' "$*" >&2; exit 1; }
log() { printf 'bootstrap-toolchain: %s\n' "$*" >&2; }
usage() {
	# Print the leading comment block after the shebang, stopping at the
	# first real statement so header edits cannot leak code into --help.
	awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
		"${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
	case "$1" in
		--root|--work) ROOT="$2"; shift 2 ;;
		--arch)       ARCH="$2"; shift 2 ;;
		--jobs)       JOBS="$2"; shift 2 ;;
		--sign-key)   SIGN_KEY="$2"; shift 2 ;;
		--pubkey)     PUBKEY="$2"; shift 2 ;;
		--source-dir) SOURCE_DIR="$2"; shift 2 ;;
		--package)    PACKAGE_ARGS+=("$2"); shift 2 ;;
		--packages)
			# Accept both "a,b" and "a b"; keep glob characters literal.
			IFS=', ' read -r -a _split <<<"$2"
			PACKAGE_ARGS+=("${_split[@]}")
			shift 2
			;;
		--from)       FROM="$2"; shift 2 ;;
		--full)       FULL=1; shift ;;
		--force)      FORCE=1; shift ;;
		--dry-run)    DRY_RUN=1; shift ;;
		-h|--help)    usage; exit 0 ;;
		*)            die "unknown arg: $1 (try --help)" ;;
	esac
done

# Canonicalize before the signing-key-in-root check and before writing any
# path into a config file.
ROOT="$(realpath -m "$ROOT")"

# ---------------------------------------------------------------------------
# Operator-only contract
# ---------------------------------------------------------------------------
if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ] || [ -n "${GITLAB_CI:-}" ] ||
   [ -n "${BUILDKITE:-}" ] || [ -n "${JENKINS_URL:-}" ] || [ -n "${TRAVIS:-}" ] ||
   [ -n "${CIRRUS_CI:-}" ] || [ -n "${PEACOCK_WORKER:-}" ] ||
   [ -n "${PEACOCK_BUILD_WORKER:-}" ] || [ -n "${PKGD_WORKER:-}" ]; then
	die "operator-only: refusing to run under CI or a build worker"
fi

# ---------------------------------------------------------------------------
# Native architecture
# ---------------------------------------------------------------------------
host_arch() {
	case "$(uname -m)" in
		x86_64|amd64)          printf 'x86_64' ;;
		aarch64|arm64)         printf 'aarch64' ;;
		armv7l|armv7h|armhf)   printf 'armv7' ;;
		*)                     printf '%s' "$(uname -m)" ;;
	esac
}

if [ -z "$ARCH" ]; then
	ARCH="$(host_arch)"
fi
[ "$ARCH" = "$(host_arch)" ] || die "bootstrap is native only: target $ARCH on $(host_arch) host"

case "$ARCH" in
	x86_64|aarch64|armv7) ;;
	*) die "unsupported native arch: $ARCH" ;;
esac

# ---------------------------------------------------------------------------
# Host tools
# ---------------------------------------------------------------------------
HOST_CC="${CC:-}"
HOST_CXX="${CXX:-}"
if [ -z "$HOST_CC" ] || [ -z "$HOST_CXX" ]; then
	if command -v gcc >/dev/null 2>&1 && command -v g++ >/dev/null 2>&1; then
		HOST_CC="${HOST_CC:-gcc}"
		HOST_CXX="${HOST_CXX:-g++}"
	elif command -v clang >/dev/null 2>&1 && command -v clang++ >/dev/null 2>&1; then
		HOST_CC="${HOST_CC:-clang}"
		HOST_CXX="${HOST_CXX:-clang++}"
	else
		die "a native C/C++ compiler is required (gcc/g++ or clang/clang++)"
	fi
fi

missing=()
for tool in make go tar gzip xz bison gawk perl python3 curl git pkg-config sha256sum realpath; do
	command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if [ ${#missing[@]} -gt 0 ]; then
	die "missing host tools: ${missing[*]}"
fi
command -v bwrap >/dev/null 2>&1 || log "warning: bwrap not found; the finished rootfs smoke test will be skipped"

# ---------------------------------------------------------------------------
# Signing key — normal genmirror package key, never a bootstrap key
# ---------------------------------------------------------------------------
if [ -z "$PUBKEY" ]; then
	case "$SIGN_KEY" in
		*.sec) PUBKEY="${SIGN_KEY%.sec}.pub" ;;
		*)     PUBKEY="$SIGN_KEY.pub" ;;
	esac
fi
[ -f "$SIGN_KEY" ] || die "normal package signing key not found: $SIGN_KEY (pass --sign-key; do not generate a bootstrap key)"
[ -f "$PUBKEY" ]   || die "package public key not found: $PUBKEY (pass --pubkey)"
SIGN_KEY="$(cd "$(dirname "$SIGN_KEY")" && pwd)/$(basename "$SIGN_KEY")"
PUBKEY="$(cd "$(dirname "$PUBKEY")" && pwd)/$(basename "$PUBKEY")"
case "$SIGN_KEY" in
	"$ROOT"/*) die "refusing to use a signing key stored inside the bootstrap root" ;;
esac
mode="$(stat -c '%a' "$SIGN_KEY" 2>/dev/null || true)"
if [ -n "$mode" ] && (( 8#$mode & 8#077 )); then
	log "warning: $SIGN_KEY is readable by group/other (mode $mode)"
fi

# ---------------------------------------------------------------------------
# Package order (Appendix B)
# ---------------------------------------------------------------------------
DEFAULT_PACKAGES=(
	linux-headers-6.16.3
	linux-headers
	binutils
	glibc
	gmp
	mpfr
	mpc
	isl
	zstd
	gcc
	"musl-cross-$ARCH"
	feather
)

# The native build tools come before musl-cross/feather in the full
# publication order (plan Appendix B rows 6-10), so the cross toolchain and
# the static package manager are built with the bootstrap native toolchain
# rather than host tools wherever the seed already supplies them.
TOOLCHAIN_CORE_PACKAGES=(
	linux-headers-6.16.3
	linux-headers
	binutils
	glibc
	gmp
	mpfr
	mpc
	isl
	zstd
	gcc
)

BUILD_TOOL_PACKAGES=(
	make m4 bison flex gawk sed grep coreutils findutils diffutils patch
	tar gzip xz
)

LIBRARY_PACKAGES=(
	zlib libffi expat ncurses readline bash perl openssl
)

BUILD_SYSTEM_PACKAGES=(
	python meson ninja pkgconf autoconf automake libtool gettext texinfo
	ca-certificates curl
)

FULL_PACKAGES=(
	"${TOOLCHAIN_CORE_PACKAGES[@]}"
	"${BUILD_TOOL_PACKAGES[@]}"
	"${LIBRARY_PACKAGES[@]}"
	"${BUILD_SYSTEM_PACKAGES[@]}"
	"musl-cross-$ARCH"
	feather
)

# Minimal shared build rootfs. Build tools are not baked in: each port
# declares the gcc/make/perl/etc. it needs in build_deps, and the sandbox
# installs them into the per-build overlay with ftr before compiling.
# glibc is explicit: published bash/coreutils do not depend on it, but a
# rootfs without libc cannot execute anything. It is the one package every
# build rootfs must carry regardless of what the other packages declare.
ROOTFS_PACKAGES=(
	feather bash coreutils sed grep tar gzip xz curl ca-certificates glibc
)

if [ ${#PACKAGE_ARGS[@]} -gt 0 ]; then
	PACKAGES=("${PACKAGE_ARGS[@]}")
elif [ "$FULL" -eq 1 ]; then
	PACKAGES=("${FULL_PACKAGES[@]}")
else
	PACKAGES=("${DEFAULT_PACKAGES[@]}")
fi

# Drop duplicates while preserving order.
declare -A seen=()
ORDERED=()
for pkg in "${PACKAGES[@]}"; do
	[ -n "$pkg" ] || continue
	if [ -z "${seen[$pkg]:-}" ]; then
		seen[$pkg]=1
		ORDERED+=("$pkg")
	fi
done
PACKAGES=("${ORDERED[@]}")

if [ -n "$FROM" ]; then
	found=0
	resumed=()
	for pkg in "${PACKAGES[@]}"; do
		if [ "$pkg" = "$FROM" ]; then
			found=1
		fi
		[ "$found" -eq 1 ] && resumed+=("$pkg")
	done
	[ "$found" -eq 1 ] || die "--from $FROM is not in the selected package order"
	PACKAGES=("${resumed[@]}")
fi

[ ${#PACKAGES[@]} -gt 0 ] || die "no packages selected"

# Every requested port must exist before the first build starts. Failing now
# is better than publishing a partial bootstrap.
missing_ports=()
for pkg in "${PACKAGES[@]}"; do
	[ -f "$REPO_ROOT/base/$pkg/package.toml" ] || missing_ports+=("$pkg")
done
if [ ${#missing_ports[@]} -gt 0 ]; then
	die "missing ports for: ${missing_ports[*]}
The full bootstrap needs these package.toml/build.sh recipes before it can publish them.
Use --package to run a subset that is ready."
fi

# ---------------------------------------------------------------------------
# Bootstrap root
# ---------------------------------------------------------------------------
SEED="$ROOT/sysroot"
REPO_DIR="$ROOT/repo/$ARCH"
WORK="$ROOT/work"
KEYS="$ROOT/keys"
CONFIG="$ROOT/config.json"
FTR_CONFIG="$ROOT/feather.conf"
FTR="$ROOT/host-ftr"
FTR_SIGN="$ROOT/ftr-sign"
PEACOCK="$ROOT/peacock-host"

log "root:   $ROOT"
log "arch:   $ARCH"
log "seed:   $SEED"
log "repo:   $REPO_DIR"
log "key:    $SIGN_KEY"
log "pubkey: $PUBKEY"
log "jobs:   $JOBS"
log "packages: ${PACKAGES[*]}"

if [ "$DRY_RUN" -eq 1 ]; then
	log "dry run: host and package selection are valid"
	exit 0
fi

mkdir -p "$ROOT" "$SEED" "$REPO_DIR" "$WORK" "$KEYS" "$SEED/etc/feather/keys" \
	"$SEED/var/lib/feather"

# ---------------------------------------------------------------------------
# Host tools built from this checkout
# ---------------------------------------------------------------------------
build_host_tools() {
	command -v "$HOST_CC" >/dev/null 2>&1 || die "host compiler not found: $HOST_CC"
	command -v "$HOST_CXX" >/dev/null 2>&1 || die "host C++ compiler not found: $HOST_CXX"

	log "building ftr-host and ftr-sign"
	(
		cd "$PROJECT_ROOT/feather"
		make clean >/dev/null 2>&1 || true
		make build tools/ftr-sign CC="$HOST_CC"
	)
	install -m 0755 "$PROJECT_ROOT/feather/ftr" "$FTR"
	install -m 0755 "$PROJECT_ROOT/feather/tools/ftr-sign" "$FTR_SIGN"

	log "building peacock-host"
	(
		cd "$PROJECT_ROOT/Peacock"
		go build -o "$PEACOCK" ./cmd/peacock
	)
}

# The rootfs-side configuration names the public key by its in-rootfs path.
# The host-side configuration names the real host path; ftr sync/install also
# receive FTR_PUBKEY so signing verification never depends on the seed layout.
write_configs() {
	install -m 0644 "$PUBKEY" "$KEYS/peacock.pub"
	install -m 0644 "$PUBKEY" "$SEED/etc/feather/keys/peacock.pub"
	printf '[[repos]]\nname = "peacock"\nurl = "file://%s"\npubkey = "%s"\n' \
		"$REPO_DIR" "$KEYS/peacock.pub" >"$FTR_CONFIG"
	printf '[[repos]]\nname = "peacock"\nurl = "file://%s"\npubkey = "/etc/feather/keys/peacock.pub"\n' \
		"$REPO_DIR" >"$SEED/etc/feather/feather.conf"
	printf '{"work_dir":"%s"}\n' "$WORK" >"$CONFIG"
}

seed_cache_from_dir() {
	[ -n "$SOURCE_DIR" ] || return 0
	[ -d "$SOURCE_DIR" ] || die "--source-dir is not a directory: $SOURCE_DIR"
	local cache="$WORK/peacock-cache/sources"
	mkdir -p "$cache"
	for pkg in "${PACKAGES[@]}"; do
		local manifest="$REPO_ROOT/base/$pkg/package.toml"
		local url
		url="$(sed -n 's/^[[:space:]]*source[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$manifest" | head -1)"
		[ -n "$url" ] || continue
		local base key
		base="$(basename "$url")"
		[ -f "$SOURCE_DIR/$base" ] || continue
		key="$(printf '%s' "$url" | sha256sum | cut -c1-12)"
		cp -f "$SOURCE_DIR/$base" "$cache/$key-$base"
		log "cached source $base"
	done
}

# Read the installed package name from the feather DB instead of parsing
# `ftr list`, whose "<name> <version>" display splits at the last dash and is
# ambiguous for names such as linux-headers / linux-headers-6.16.3.
db_has_package() {
	local want="$1" dir name
	for dir in "$SEED/var/lib/feather/local"/*; do
		[ -f "$dir/manifest.toml" ] || continue
		name="$(sed -n 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$dir/manifest.toml" | head -1)"
		[ "$name" = "$want" ] && return 0
	done
	return 1
}

ftr_env() {
	FTR_DB_ROOT="$SEED/var/lib/feather"
	FTR_CONFIG="$FTR_CONFIG"
	FTR_PUBKEY="$KEYS/peacock.pub"
	export FTR_DB_ROOT FTR_CONFIG FTR_PUBKEY
}

# Publish one signed artifact: payload first, then its signature, then a
# regenerated and signed index. Temporary names + atomic renames keep a
# reader from observing an index that references a missing archive.
publish_artifact() {
	local artifact="$1" base
	base="$(basename "$artifact")"
	cp -f "$artifact" "$REPO_DIR/.$base.tmp"
	"$FTR_SIGN" "$SIGN_KEY" "$REPO_DIR/.$base.tmp" "$REPO_DIR/.$base.sig.tmp" "peacock package"
	mv -f "$REPO_DIR/.$base.tmp" "$REPO_DIR/$base"
	mv -f "$REPO_DIR/.$base.sig.tmp" "$REPO_DIR/$base.sig"
	log "published $base"
}

publish_index() {
	"$FTR" index --arch "$ARCH" --name peacock -o "$REPO_DIR/.index.toml.tmp" "$REPO_DIR"
	"$FTR_SIGN" "$SIGN_KEY" "$REPO_DIR/.index.toml.tmp" "$REPO_DIR/.index.toml.sig.tmp" "peacock index"
	mv -f "$REPO_DIR/.index.toml.tmp" "$REPO_DIR/index.toml"
	mv -f "$REPO_DIR/.index.toml.sig.tmp" "$REPO_DIR/index.toml.sig"
}

install_package() {
	local pkg="$1"
	ftr_env
	"$FTR" sync
	"$FTR" install --root "$SEED" --arch "$ARCH" "$pkg"
	db_has_package "$pkg" || die "$pkg was not recorded in the seed feather DB"
}

find_artifact() {
	local pkg="$1" manifest candidate
	local pkgdir="$WORK/packages/$ARCH"
	[ -d "$pkgdir" ] || return 1
	# Newest first: a rebuild can leave the previous version behind.
	while IFS= read -r candidate; do
		[ -f "$candidate" ] || continue
		manifest="$(tar -xOf "$candidate" manifest.toml 2>/dev/null | sed -n 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' | head -1)"
		[ "$manifest" = "$pkg" ] && { printf '%s\n' "$candidate"; return 0; }
	done < <(ls -t "$pkgdir"/*.feather 2>/dev/null)
	return 1
}

build_package() {
	local pkg="$1" artifact
	log "building $pkg"
	# Keep peacock's own output off stdout so the caller captures only the
	# artifact path returned below.
	PEACOCK_PORTS_DIR="$REPO_ROOT" PEACOCK_JOBS="$JOBS" \
		"$PEACOCK" --config "$CONFIG" build-packages \
		--arch "$ARCH" \
		--flavor arch \
		--host-build \
		--seed-root "$SEED" \
		--package "$pkg" \
		--rebuild >&2
	artifact="$(find_artifact "$pkg")" || die "no artifact with manifest name $pkg in $WORK/packages/$ARCH"
	printf '%s\n' "$artifact"
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------
build_host_tools
write_configs
seed_cache_from_dir
if [ -n "$SOURCE_DIR" ]; then
	PEACOCK_SOURCE_DIR="$SOURCE_DIR"
	export PEACOCK_SOURCE_DIR
fi

for pkg in "${PACKAGES[@]}"; do
	if [ "$FORCE" -eq 0 ] && db_has_package "$pkg"; then
		log "already installed: $pkg (use --force to rebuild)"
		continue
	fi

	artifact="$(build_package "$pkg")"
	publish_artifact "$artifact"
	publish_index
	install_package "$pkg"
	# The package is published and installed; its host-build tree is now the
	# largest disposable object in the work dir. Reclaim it so the full
	# bootstrap does not accumulate every source tree on a small host.
	rm -rf "$WORK/host-build"
done

# Re-index once at the end even when every package was skipped, so the local
# repository always matches its payloads.
publish_index

log "bootstrap complete"
log "repository: $REPO_DIR"
log "seed:       $SEED"
rootfs_args=""
for pkg in "${ROOTFS_PACKAGES[@]}"; do
	rootfs_args+=" --package $pkg"
done
log "next: peacock-host rootfs build --arch $ARCH --name peacock-build \\"
log "        $rootfs_args \\"
log "        --repo file://$REPO_DIR --pubkey $KEYS/peacock.pub \\"
log "        --out <rootfs-out> --version <version>"
log "then verify with --require-package feather, sign it with the rootfs key on the signer host, and publish it"
