#!/usr/bin/env bash
# build-native-arch.sh — build one Arch Linux native package from a peacock-ports
# port, inside an Arch build chroot (aarch64 or x86_64).
#
# The port's build.sh stays the single source of truth for the payload. This
# producer generates a PKGBUILD that sources it, runs makepkg as the chroot's
# unprivileged "build" user, and copies the resulting .pkg.tar.zst out.
#
# Usage:
#   ./tools/build-native-arch.sh --spec native/arch/<pkg>.toml \
#       --chroot "$HOME/.local/var/peacock/build-chroot/aarch64" \
#       --out out/native/arch [--sign-key <gpg-key>] \
#       --repo out/native/arch/stable/aarch64
#
# The chroot must already have base-devel + fakeroot and an unprivileged
# "build" user. /dev /proc /sys /run are bind-mounted for the build and
# unmounted again on exit.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC="" CHROOT="" OUT="" SIGN_KEY="" REPO_DIR=""

die() { printf 'build-native-arch: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
		--spec)     SPEC="$2"; shift 2 ;;
		--chroot)   CHROOT="$2"; shift 2 ;;
		--out)      OUT="$2"; shift 2 ;;
		--sign-key) SIGN_KEY="$2"; shift 2 ;;
		--repo)     REPO_DIR="$2"; shift 2 ;;
		-h|--help)  sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
		*)          die "unknown arg: $1" ;;
	esac
done

[ -n "$SPEC" ]   || die "--spec is required"
[ -n "$CHROOT" ] || die "--chroot is required"
[ -f "$SPEC" ]   || die "spec not found: $SPEC"
[ -d "$CHROOT" ] || die "chroot not found: $CHROOT"
[ -n "$OUT" ]    || OUT="$REPO_ROOT/out/native/arch/$(basename "$CHROOT")"

CHROOT="$(cd "$CHROOT" && pwd)"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
if [ -n "$REPO_DIR" ]; then
	mkdir -p "$REPO_DIR"
	REPO_DIR="$(cd "$REPO_DIR" && pwd)"
fi

command -v python3 >/dev/null || die "python3 is required to read the spec"
if [ -n "$REPO_DIR" ]; then
	command -v repo-add >/dev/null || die "repo-add is required for --repo"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Parse the native spec + the port manifest and emit a PKGBUILD + meta.env.
python3 - "$SPEC" "$REPO_ROOT" "$TMP" <<'PY'
import pathlib, shlex, sys, tomllib

spec_path = pathlib.Path(sys.argv[1])
repo_root = pathlib.Path(sys.argv[2]).resolve()
tmp = pathlib.Path(sys.argv[3])

# The spec lives at native/<flavor>/<pkg>.toml; the flavor's alias table is
# the per-distro map used to resolve canonical dependency names.
flavor = spec_path.parent.name
if not (repo_root / "flavors" / flavor).is_dir():
    sys.exit(
        f"build-native-arch: spec must live under native/<flavor>/ with a "
        f"matching flavors/<flavor>/: {spec_path}"
    )
sys.path.insert(0, str(repo_root / "tools"))
import native_deps

spec = tomllib.loads(spec_path.read_text())
pkg = spec["package"]
port_rel = pkg["port"]
port_dir = (repo_root / port_rel).resolve()
if repo_root not in port_dir.parents:
    sys.exit(f"build-native-arch: port escapes repo: {port_rel}")
manifest_path = port_dir / "package.toml"
build_sh_path = port_dir / "build.sh"
if not manifest_path.is_file():
    sys.exit(f"build-native-arch: missing {manifest_path}")
if not build_sh_path.is_file():
    sys.exit(f"build-native-arch: missing {build_sh_path}")

manifest = tomllib.loads(manifest_path.read_text())
mpkg = manifest["package"]

name = pkg["name"]
if not name.startswith("peacock-"):
    sys.exit(f"build-native-arch: native package name must start with peacock-: {name}")
version = mpkg["version"]
if any(c in version for c in "-:/ \t"):
    sys.exit(f"build-native-arch: pkgver {version!r} is not a valid Arch version")
desc = mpkg.get("description", "")
pkgrel = int(pkg.get("pkgrel", 1))
archs = pkg.get("arch") or ["any"]
depends = native_deps.resolve_native_deps(
    list(pkg.get("depends") or []),
    native_deps.load_native_map(repo_root, flavor),
)
makedepends = pkg.get("makedepends") or []
optdepends = pkg.get("optdepends") or []
provides = pkg.get("provides") or []
conflicts = pkg.get("conflicts") or []
replaces = pkg.get("replaces") or []

def arr(xs):
    return "(" + " ".join(shlex.quote(str(x)) for x in xs) + ")"

lines = [
    f"pkgname={shlex.quote(name)}",
    f"pkgver={shlex.quote(version)}",
    f"pkgrel={pkgrel}",
    f"pkgdesc={shlex.quote(desc)}",
    f"arch={arr(archs)}",
]
if depends:
    lines.append(f"depends={arr(depends)}")
if makedepends:
    lines.append(f"makedepends={arr(makedepends)}")
if optdepends:
    lines.append(f"optdepends={arr(optdepends)}")
if provides:
    lines.append(f"provides={arr(provides)}")
if conflicts:
    lines.append(f"conflicts={arr(conflicts)}")
if replaces:
    lines.append(f"replaces={arr(replaces)}")
lines += [
    "options=('!strip')",
    "source=('build.sh')",
    "sha256sums=('SKIP')",
    "",
    "# Run the Peacock phase model inside makepkg's fakeroot package() phase,",
    "# where $pkgdir is set. Sourcing build.sh redefines these names inside",
    "# the subshell, so the calls below reach the port's own functions.",
    "package() {",
    "  (",
    "    set -e",
    '    . "$srcdir/build.sh"',
    '    if [ "$(type -t prepare || true)" = "function" ]; then prepare; fi',
    '    if [ "$(type -t build || true)" = "function" ]; then build; fi',
    "    package",
    "  )",
    "}",
]
(tmp / "PKGBUILD").write_text("\n".join(lines) + "\n")

meta = {
    "PKGNAME": name,
    "PKGVER": version,
    "PKGREL": str(pkgrel),
    "PKGDESC": desc,
    "PORT_DIR": str(port_dir),
}
(tmp / "meta.env").write_text(
    "".join(f"{k}={shlex.quote(v)}\n" for k, v in meta.items())
    + "DEPENDS=" + arr(depends) + "\n"
    + "MAKEDEPENDS=" + arr(makedepends) + "\n"
)
PY

# shellcheck disable=SC1091
. "$TMP/meta.env"

if [ ${#DEPENDS[@]} -gt 0 ]; then
	echo "build-native-arch: depends: ${DEPENDS[*]}"
fi

BUILD_UID="$(sudo chroot "$CHROOT" /usr/bin/id -u build 2>/dev/null || true)"
BUILD_GID="$(sudo chroot "$CHROOT" /usr/bin/id -g build 2>/dev/null || true)"
[ -n "$BUILD_UID" ] || die "chroot has no 'build' user (create one with: sudo chroot '$CHROOT' useradd -m build)"
[ -n "$BUILD_GID" ] || die "chroot has no group for the 'build' user"

BUILD_REL="/build/peacock-native/$PKGNAME"
BUILD_DIR="$CHROOT$BUILD_REL"

echo "build-native-arch: $PKGNAME $PKGVER-$PKGREL ($(basename "$CHROOT"))"
sudo rm -rf "$BUILD_DIR"
sudo mkdir -p "$BUILD_DIR"
sudo install -m644 "$TMP/PKGBUILD" "$BUILD_DIR/PKGBUILD"
sudo install -m644 "$PORT_DIR/build.sh" "$BUILD_DIR/build.sh"
sudo chown -R "$BUILD_UID:$BUILD_GID" "$BUILD_DIR"

# makepkg needs a working /dev (fakeroot, /dev/null), /proc and /sys.
MOUNTS=()
cleanup() {
	for m in "${MOUNTS[@]}"; do
		sudo umount "$m" 2>/dev/null || true
	done
}
trap 'cleanup; rm -rf "$TMP"' EXIT
for m in dev proc sys run; do
	if ! mountpoint -q "$CHROOT/$m"; then
		sudo mkdir -p "$CHROOT/$m"
		sudo mount --bind "/$m" "$CHROOT/$m"
		MOUNTS+=("$CHROOT/$m")
	fi
done

if [ ${#MAKEDEPENDS[@]} -gt 0 ]; then
	echo "build-native-arch: installing makedepends: ${MAKEDEPENDS[*]}"
	sudo chroot "$CHROOT" /usr/bin/pacman -S --needed --noconfirm "${MAKEDEPENDS[@]}"
fi

echo "build-native-arch: running makepkg in $CHROOT$BUILD_REL"
sudo chroot "$CHROOT" /bin/su - build -c \
	"cd '$BUILD_REL' && PKGEXT=.pkg.tar.zst makepkg -f --nodeps --noconfirm"

ARTIFACT="$(sudo find "$BUILD_DIR" -maxdepth 1 -name "$PKGNAME-$PKGVER-$PKGREL-*.pkg.tar.zst" -printf '%T@ %p\n' \
	| sort -nr | head -1 | cut -d' ' -f2-)"
[ -n "$ARTIFACT" ] || die "makepkg produced no .pkg.tar.zst in $BUILD_DIR"

BASE="$(basename "$ARTIFACT")"
sudo cp -f "$ARTIFACT" "$OUT/$BASE"
sudo chown "$(id -u):$(id -g)" "$OUT/$BASE"
echo "build-native-arch: package -> $OUT/$BASE"

if [ -n "$SIGN_KEY" ]; then
	gpg --batch --yes --detach-sign --local-user "$SIGN_KEY" \
		--output "$OUT/$BASE.sig" "$OUT/$BASE"
	echo "build-native-arch: signature -> $OUT/$BASE.sig"
fi

if [ -n "$REPO_DIR" ]; then
	mkdir -p "$REPO_DIR"
	if [ "$REPO_DIR" != "$OUT" ]; then
		cp -f "$OUT/$BASE" "$REPO_DIR/$BASE"
		if [ -f "$OUT/$BASE.sig" ]; then
			cp -f "$OUT/$BASE.sig" "$REPO_DIR/$BASE.sig"
		fi
	fi
	DB="$REPO_DIR/peacock.db.tar.zst"
	if [ -n "$SIGN_KEY" ]; then
		repo-add --sign --key "$SIGN_KEY" "$DB" "$REPO_DIR/$BASE"
	else
		repo-add "$DB" "$REPO_DIR/$BASE"
	fi
	echo "build-native-arch: repo -> $DB"
fi
