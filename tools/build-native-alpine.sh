#!/usr/bin/env bash
# build-native-alpine.sh — build one Alpine native package from a peacock-ports
# port, inside an Alpine build chroot (aarch64 or x86_64).
#
# The port's build.sh stays the single source of truth for the payload. This
# producer generates an APKBUILD that sources it, runs abuild as the chroot's
# unprivileged "build" user, and copies the resulting .apk out.
#
# Usage:
#   ./tools/build-native-alpine.sh --spec native/alpine/<pkg>.toml \
#       --chroot "$HOME/.local/var/peacock/build-chroot/alpine/aarch64" \
#       --out out/native/alpine [--sign-key <rsa-key>] \
#       [--key-name <published-pubkey>] \
#       --repo out/native/alpine/stable/aarch64
#
# --key-name is the public-key filename the device installs under
# /etc/apk/keys/ (for example peacock-native.rsa.pub). Package and index
# signatures embed this name; it defaults to <sign-key>.pub. Publish the
# repo's public key under the same name.
#
# Pass the channel's <arch>/ payload directory (for example
# out/native/alpine/stable/aarch64) as --repo to produce a tree that
# can be uploaded as-is; apk appends /<arch>/ to the channel URL.
#
# The chroot must be an Alpine rootfs with alpine-sdk (abuild 3.x, which has
# `apk index --rewrite-arch`), fakeroot, an unprivileged "build" user, and
# (for signing) an abuild RSA key. /dev /proc /sys /run are bind-mounted for
# the build and unmounted again on exit.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC="" CHROOT="" OUT="" SIGN_KEY="" KEY_NAME="" REPO_DIR=""

die() { printf 'build-native-alpine: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
		--spec)     SPEC="$2"; shift 2 ;;
		--chroot)   CHROOT="$2"; shift 2 ;;
		--out)      OUT="$2"; shift 2 ;;
		--sign-key) SIGN_KEY="$2"; shift 2 ;;
		--key-name) KEY_NAME="$2"; shift 2 ;;
		--repo)     REPO_DIR="$2"; shift 2 ;;
		-h|--help)  sed -n '2,27p' "${BASH_SOURCE[0]}"; exit 0 ;;
		*)          die "unknown arg: $1" ;;
	esac
done

[ -n "$SPEC" ]   || die "--spec is required"
[ -n "$CHROOT" ] || die "--chroot is required"
[ -f "$SPEC" ]   || die "spec not found: $SPEC"
[ -d "$CHROOT" ] || die "chroot not found: $CHROOT"
[ -n "$OUT" ]    || OUT="$REPO_ROOT/out/native/alpine/$(basename "$CHROOT")"

CHROOT="$(cd "$CHROOT" && pwd)"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
if [ -n "$REPO_DIR" ]; then
	mkdir -p "$REPO_DIR"
	REPO_DIR="$(cd "$REPO_DIR" && pwd)"
fi
if [ -n "$SIGN_KEY" ]; then
	[ -f "$SIGN_KEY" ] || die "signing key not found: $SIGN_KEY"
	[ -f "$SIGN_KEY.pub" ] || die "signing public key not found: $SIGN_KEY.pub"
	SIGN_KEY="$(cd "$(dirname "$SIGN_KEY")" && pwd)/$(basename "$SIGN_KEY")"
fi
if [ -n "$KEY_NAME" ]; then
	[ -n "$SIGN_KEY" ] || die "--key-name requires --sign-key"
	case "$KEY_NAME" in
		*/*|"") die "--key-name must be a bare filename" ;;
		*.pub)  ;;
		*)      die "--key-name must end in .pub (apk's key filename)" ;;
	esac
fi

command -v python3 >/dev/null || die "python3 is required to read the spec"
[ -x "$CHROOT/usr/bin/abuild" ] || die "chroot has no abuild (install alpine-sdk)"
[ -x "$CHROOT/sbin/apk" ]       || die "chroot has no apk"
[ -x "$CHROOT/usr/bin/fakeroot" ] || die "chroot has no fakeroot"

# Alpine indexes are per-architecture: even architecture-independent packages
# are indexed with the repository's arch (apk appends /<arch>/ when fetching).
REPO_ARCH="$(sudo chroot "$CHROOT" /sbin/apk index --print-arch 2>/dev/null || true)"
[ -n "$REPO_ARCH" ] || die "could not determine the chroot's apk architecture"

TMP="$(mktemp -d)"
BUILD_DIR="" MOUNTS=() KEY_IN_CHROOT="" KEY_CONF="" PUB_IN_CHROOT="" PUB_KEY_NAME="" PUB_INSTALLED=0
cleanup() {
	for m in "${MOUNTS[@]}"; do
		sudo umount "$m" 2>/dev/null || true
	done
	if [ -n "$KEY_IN_CHROOT" ]; then
		sudo rm -f "$CHROOT$KEY_IN_CHROOT" "$CHROOT$KEY_IN_CHROOT.pub" \
			"$CHROOT$PUB_IN_CHROOT" "$CHROOT$KEY_CONF" 2>/dev/null || true
	fi
	if [ "$PUB_INSTALLED" = 1 ] && [ -n "$PUB_KEY_NAME" ]; then
		sudo rm -f "$CHROOT/etc/apk/keys/$PUB_KEY_NAME" 2>/dev/null || true
	fi
	rm -rf "$TMP"
}
trap cleanup EXIT

# Parse the native spec + the port manifest and emit an APKBUILD + meta.env.
python3 - "$SPEC" "$REPO_ROOT" "$TMP" "$REPO_ARCH" <<'PY'
import hashlib, pathlib, re, shlex, sys, tomllib

spec_path = pathlib.Path(sys.argv[1])
repo_root = pathlib.Path(sys.argv[2]).resolve()
tmp = pathlib.Path(sys.argv[3])
repo_arch = sys.argv[4]

# The spec lives at native/<flavor>/<pkg>.toml; the flavor's alias table is
# the per-distro map used to resolve canonical dependency names.
flavor = spec_path.parent.name
if not (repo_root / "flavors" / flavor).is_dir():
    sys.exit(
        f"build-native-alpine: spec must live under native/<flavor>/ with a "
        f"matching flavors/<flavor>/: {spec_path}"
    )
sys.path.insert(0, str(repo_root / "tools"))
import native_deps

spec = tomllib.loads(spec_path.read_text())
pkg = spec["package"]
port_rel = pkg["port"]
port_dir = (repo_root / port_rel).resolve()
if repo_root not in port_dir.parents:
    sys.exit(f"build-native-alpine: port escapes repo: {port_rel}")
manifest_path = port_dir / "package.toml"
build_sh_path = port_dir / "build.sh"
if not manifest_path.is_file():
    sys.exit(f"build-native-alpine: missing {manifest_path}")
if not build_sh_path.is_file():
    sys.exit(f"build-native-alpine: missing {build_sh_path}")

manifest = tomllib.loads(manifest_path.read_text())
mpkg = manifest["package"]

name = pkg["name"]
if not name.startswith("peacock-"):
    sys.exit(f"build-native-alpine: native package name must start with peacock-: {name}")
if not re.fullmatch(r"[a-z0-9][a-z0-9+._-]*", name):
    sys.exit(f"build-native-alpine: invalid Alpine package name: {name}")
version = mpkg["version"]
if any(c in version for c in "-:/ \t"):
    sys.exit(f"build-native-alpine: pkgver {version!r} is not a valid Alpine version")
desc = mpkg.get("description", "")
pkgrel = int(pkg.get("pkgrel", 1))
archs = pkg.get("arch") or []
if not archs:
    sys.exit("build-native-alpine: arch must be a non-empty list")
if "any" in archs:
    sys.exit("build-native-alpine: use arch = [\"noarch\"] for architecture-independent packages")
bad_archs = [a for a in archs if a not in ("noarch", repo_arch)]
if bad_archs:
    sys.exit(f"build-native-alpine: spec arch {bad_archs} does not match chroot arch {repo_arch}")
license = pkg.get("license")
if not license:
    sys.exit("build-native-alpine: Alpine specs require a license")
url = pkg.get("url", "https://peacockos.org")
depends = native_deps.resolve_native_deps(
    list(pkg.get("depends") or []),
    native_deps.load_native_map(repo_root, flavor),
)
makedepends = list(pkg.get("makedepends") or [])
provides = list(pkg.get("provides") or [])
replaces = list(pkg.get("replaces") or [])
conflicts = list(pkg.get("conflicts") or [])
if pkg.get("optdepends"):
    sys.exit("build-native-alpine: Alpine has no optdepends; use depends or drop the field")

# Alpine expresses conflicts as !name entries in depends.
runtime_deps = depends + [f"!{c}" for c in conflicts]

def q(s):
    return shlex.quote(str(s))

def join(xs):
    return q(" ".join(str(x) for x in xs))

sha = hashlib.sha512(build_sh_path.read_bytes()).hexdigest()

lines = [
    f"# Generated by build-native-alpine.sh from {spec_path}; do not edit.",
    "# Maintainer: PeacockOS <packages@peacockos.org>",
    f"pkgname={q(name)}",
    f"pkgver={q(version)}",
    f"pkgrel={pkgrel}",
    f"pkgdesc={q(desc)}",
    f"url={q(url)}",
    f"arch={q(' '.join(archs))}",
    f"license={q(license)}",
    f"depends={join(runtime_deps)}",
    f"makedepends={join(makedepends)}",
    f"provides={join(provides)}",
    f"replaces={join(replaces)}",
    "options=\"!strip !check\"",
    "source=\"build.sh\"",
    "builddir=\"$srcdir\"",
    f"sha512sums=\"{sha}  build.sh\"",
    "",
    "package() {",
    "  set -e",
    "  . \"$srcdir/build.sh\"",
    "  if command -v prepare >/dev/null 2>&1; then prepare; fi",
    "  if command -v build >/dev/null 2>&1; then build; fi",
    "  package",
    "}",
]
(tmp / "APKBUILD").write_text("\n".join(lines) + "\n")

meta = {
    "PKGNAME": name,
    "PKGVER": version,
    "PKGREL": str(pkgrel),
    "PKGDESC": desc,
    "PORT_DIR": str(port_dir),
}
with (tmp / "meta.env").open("w") as f:
    for k, v in meta.items():
        f.write(f"{k}={q(v)}\n")
    f.write("DEPENDS=(" + " ".join(q(x) for x in depends) + ")\n")
    f.write("MAKEDEPENDS=(" + " ".join(q(x) for x in makedepends) + ")\n")
PY

# shellcheck disable=SC1091
. "$TMP/meta.env"

if [ ${#DEPENDS[@]} -gt 0 ]; then
	echo "build-native-alpine: depends: ${DEPENDS[*]}"
fi

BUILD_UID="$(sudo chroot "$CHROOT" /usr/bin/id -u build 2>/dev/null || true)"
BUILD_GID="$(sudo chroot "$CHROOT" /usr/bin/id -g build 2>/dev/null || true)"
[ -n "$BUILD_UID" ] || die "chroot has no 'build' user (create one with: adduser -D build && addgroup build abuild)"
[ -n "$BUILD_GID" ] || die "chroot has no group for the 'build' user"

BUILD_REL="/build/peacock-native/$PKGNAME"
BUILD_DIR="$CHROOT$BUILD_REL"

echo "build-native-alpine: $PKGNAME $PKGVER-r$PKGREL ($(basename "$CHROOT"))"
sudo rm -rf "$BUILD_DIR"
sudo mkdir -p "$BUILD_DIR"
sudo install -m644 "$TMP/APKBUILD" "$BUILD_DIR/APKBUILD"
sudo install -m644 "$PORT_DIR/build.sh" "$BUILD_DIR/build.sh"

if [ -n "$SIGN_KEY" ]; then
	KEY_IN_CHROOT="/build/peacock-native/keys/$(basename "$SIGN_KEY")"
	KEY_CONF="/build/peacock-native/abuild.conf"
	PUB_KEY_NAME="${KEY_NAME:-$(basename "$SIGN_KEY").pub}"
	PUB_IN_CHROOT="/build/peacock-native/keys/$PUB_KEY_NAME"
	sudo mkdir -p "$CHROOT/build/peacock-native/keys"
	sudo install -m600 "$SIGN_KEY" "$CHROOT$KEY_IN_CHROOT"
	sudo install -m644 "$SIGN_KEY.pub" "$CHROOT$PUB_IN_CHROOT"
	printf 'PACKAGER_PRIVKEY="%s"\nPACKAGER_PUBKEY="%s"\n' \
		"$KEY_IN_CHROOT" "$PUB_IN_CHROOT" | sudo tee "$CHROOT$KEY_CONF" >/dev/null
	sudo chmod 644 "$CHROOT$KEY_CONF"
	sudo chown -R "$BUILD_UID:$BUILD_GID" "$CHROOT/build/peacock-native/keys"
	if [ -e "$CHROOT/etc/apk/keys/$PUB_KEY_NAME" ]; then
		cmp -s "$SIGN_KEY.pub" "$CHROOT/etc/apk/keys/$PUB_KEY_NAME" \
			|| die "chroot already has a different key named $PUB_KEY_NAME"
	else
		sudo install -m644 "$SIGN_KEY.pub" "$CHROOT/etc/apk/keys/$PUB_KEY_NAME"
		PUB_INSTALLED=1
	fi
fi
sudo chown -R "$BUILD_UID:$BUILD_GID" "$BUILD_DIR"

# abuild needs a working /dev, /proc, /sys and /run.
for m in dev proc sys run; do
	if ! mountpoint -q "$CHROOT/$m"; then
		sudo mkdir -p "$CHROOT/$m"
		sudo mount --bind "/$m" "$CHROOT/$m"
		MOUNTS+=("$CHROOT/$m")
	fi
done

if [ ${#MAKEDEPENDS[@]} -gt 0 ]; then
	echo "build-native-alpine: installing makedepends: ${MAKEDEPENDS[*]}"
	sudo chroot "$CHROOT" /sbin/apk add --no-cache "${MAKEDEPENDS[@]}"
fi

ABUILD_ENV=""
if [ -n "$SIGN_KEY" ]; then
	ABUILD_ENV="ABUILD_USERCONF='$KEY_CONF'"
fi

echo "build-native-alpine: running abuild in $CHROOT$BUILD_REL"
sudo chroot "$CHROOT" /bin/su - build -c \
	"cd '$BUILD_REL' && $ABUILD_ENV abuild -r -d -P '$BUILD_REL/repo'"

APK="$(sudo find "$BUILD_DIR/repo" -name "$PKGNAME-$PKGVER-r$PKGREL.apk" -print -quit)"
[ -n "$APK" ] || die "abuild produced no .apk in $BUILD_DIR/repo"
BASE="$(basename "$APK")"
sudo cp -f "$APK" "$OUT/$BASE"
sudo chown "$(id -u):$(id -g)" "$OUT/$BASE"
echo "build-native-alpine: package -> $OUT/$BASE"

if [ -n "$REPO_DIR" ]; then
	STAGE_REL="/build/peacock-native/repo-stage"
	STAGE="$CHROOT$STAGE_REL"
	sudo rm -rf "$STAGE"
	sudo mkdir -p "$STAGE"
	if [ -d "$REPO_DIR" ]; then
		sudo cp -a "$REPO_DIR"/. "$STAGE"/ 2>/dev/null || true
	fi
	sudo cp -f "$APK" "$STAGE/$BASE"

	cat > "$TMP/index.sh" <<'EOS'
#!/bin/sh
set -e
dir="$1"
key="$2"
arch="$3"
keyname="$4"
cd "$dir"
set -- *.apk
[ -e "$1" ] || { echo "no .apk files to index" >&2; exit 1; }
apk index --rewrite-arch "$arch" -o APKINDEX.tar.gz "$@"
if [ -n "$key" ]; then
	abuild-sign -k "$key" -p "$keyname" APKINDEX.tar.gz
fi
EOS
	sudo install -m755 "$TMP/index.sh" "$STAGE/index.sh"
	sudo chown -R "$BUILD_UID:$BUILD_GID" "$STAGE"
	sudo chroot "$CHROOT" /bin/su - build -c \
		"cd '$STAGE_REL' && ./index.sh '$STAGE_REL' '$KEY_IN_CHROOT' '$REPO_ARCH' '$PUB_KEY_NAME'"

	sudo cp -f "$STAGE/APKINDEX.tar.gz" "$REPO_DIR/APKINDEX.tar.gz"
	if [ -n "$SIGN_KEY" ]; then
		sudo cp -f "$SIGN_KEY.pub" "$REPO_DIR/$PUB_KEY_NAME"
	fi
	if [ "$REPO_DIR" != "$OUT" ]; then
		sudo cp -f "$OUT/$BASE" "$REPO_DIR/$BASE"
	fi
	sudo chown "$(id -u):$(id -g)" "$REPO_DIR/APKINDEX.tar.gz" "$REPO_DIR/$BASE"
	if [ -n "$SIGN_KEY" ]; then
		sudo chown "$(id -u):$(id -g)" "$REPO_DIR/$PUB_KEY_NAME"
	fi
	echo "build-native-alpine: repo -> $REPO_DIR/APKINDEX.tar.gz"
fi
