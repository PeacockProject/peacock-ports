# shellcheck shell=sh
# prp-xiaomi-daisy — build the PRP recovery boot.img for daisy. prepare()
# (default) extracts PRP master (strip 1), then adapts the upstream feather
# assembly to the package sandbox; build() runs PRP's make targets verbatim
# (the PRP-trimmed kernel + static busybox come from the ftr-installed build
# deps at /boot/zImage + /usr/bin/busybox); package() stages the boot.img.
# daisy's config is monolithic, so the PRP rootfs is embedded in the initramfs
# and there is no separate PRP_ROOTFS image to package.

prepare() {
  default_prepare

  # PRP smoke-tests the cross-built busybox by executing it, which needs
  # qemu-aarch64. The x86_64 image chroot does not carry qemu; the busybox
  # build dep is already a verified static aarch64 ELF, so fall back to a
  # file(1) arch check when no emulator is available.
  python3 - <<'PY'
from pathlib import Path

p = Path("scripts/build-initramfs.sh")
s = p.read_text()
old = '  mode="$(busybox_qemu_for "$bb")"\n  [[ -n "$mode" ]] || return 1\n'
new = (
    '  mode="$(busybox_qemu_for "$bb")"\n'
    '  if [[ -z "$mode" ]]; then\n'
    '    # No emulator for a cross-arch binary: verify the file format/arch.\n'
    '    file "$bb" | grep -Eq "ELF (64-bit|32-bit).*(ARM|x86-64)" || return 1\n'
    '    return 0\n'
    '  fi\n'
)
assert old in s, "busybox_smoke_ok anchor missing"
p.write_text(s.replace(old, new, 1))
PY

  # PRP's upstream feather assembly assumes a sibling Peacock/feather/ports
  # checkout and rebuilds the shared ports with the Peacock CLI. Inside this
  # package sandbox there is no such checkout (and no host Peacock); the shared
  # ports are published, signed aarch64 packages in genmirror. Install those
  # verified artifacts directly, keep the locally built prp-gui/prpd/
  # prp-runtime/prp-base packages unsigned, and stage the kernel modules from
  # the build dep.
  python3 - <<'PY'
from pathlib import Path

p = Path("scripts/assemble-rootfs-feather.sh")
s = p.read_text()

old_tools = '''PEACOCK="${PEACOCK_BIN:-$PROJECT_ROOT/Peacock/peacock}"
FEATHER_DIR="${FEATHER_DIR:-$PROJECT_ROOT/feather}"
FTR="${FTR_BIN:-$FEATHER_DIR/ftr}"
GENKEY="${GENKEY_BIN:-$FEATHER_DIR/tools/gen-keypair}"
SIGN="${SIGN_BIN:-$FEATHER_DIR/tools/ftr-sign}"
PKG_STORE="${PEACOCK_PKG_STORE:-$HOME/.local/var/peacock/packages/$ARCH}"

for t in "$PEACOCK" "$FTR" "$GENKEY" "$SIGN"; do
  [[ -x "$t" ]] || die "required tool not found/executable: $t"
done'''
new_tools = '''# This runs inside the Peacock package sandbox: host tools come from
# build_dep_packages (feather installs ftr), not a sibling checkout.
FTR="${FTR_BIN:-/usr/bin/ftr}"
PKG_STORE="${PEACOCK_PKG_STORE:-$HOME/.local/var/peacock/packages/$ARCH}"

[[ -x "$FTR" ]] || die "required tool not found/executable: $FTR"'''
assert old_tools in s, "assemble tool anchors missing"
s = s.replace(old_tools, new_tools, 1)

start = s.index('echo "assemble: building shared ports for $ARCH …"')
end_marker = ('[[ -n "$feather_pkg" ]] && cp "$feather_pkg" "$REPO/"'
              ' || echo "assemble: WARN feather (ftr) package missing" >&2\n')
end = s.index(end_marker) + len(end_marker)
s = s[:start] + (
    '# The shared ports are published, signed aarch64 packages in the genmirror\n'
    '# channel. Rebuilding them here would need a host Peacock CLI and a ports\n'
    '# checkout; the on-device installer must also consume these exact artifacts.\n'
    'echo "assemble: shared ports come from genmirror $GENMIRROR_CHANNEL/$ARCH"\n'
) + s[end:]

old_install = '''echo "assemble: signing + indexing …"
"$GENKEY" "prp-build-${ARCH}" "$KEYS/k.pub" "$KEYS/k.sec" "prp build key" >/dev/null
export FTR_PUBKEY="$KEYS/k.pub"
for f in "$REPO"/*.feather; do "$SIGN" "$KEYS/k.sec" "$f" "$f.sig" "prp" >/dev/null; done
"$FTR" index --arch "$ARCH" --name prp "$REPO" >/dev/null
"$SIGN" "$KEYS/k.sec" "$REPO/index.toml" "$REPO/index.toml.sig" "prp index" >/dev/null

echo "assemble: installing prp-base into the stage …"
export FTR_DB_ROOT="$STAGE/var/lib/feather"
export FTR_CONFIG="$WORK/feather.conf"
printf '[[repos]]\\nname = "prp"\\nurl = "file://%s"\\npubkey = "%s"\\n' "$REPO" "$KEYS/k.pub" >"$WORK/feather.conf"
"$FTR" sync
"$FTR" install --root "$STAGE" --arch "$ARCH" prp-base'''
new_install = '''echo "assemble: installing PRP base from genmirror …"
export FTR_DB_ROOT="$STAGE/var/lib/feather"
export FTR_CONFIG="$WORK/feather.conf"
# Same trust anchor the PRP runtime ships for the on-device installer.
GENMIRROR_KEY="$PRP_ROOT/initramfs/rootfs$GENMIRROR_PUBKEY"
[[ -f "$GENMIRROR_KEY" ]] || die "genmirror pubkey missing: $GENMIRROR_KEY"
printf '[[repos]]\\nname = "%s"\\nurl = "%s/%s/%s"\\npubkey = "%s"\\n' \\
  "$GENMIRROR_REPO_NAME" "$GENMIRROR_URL" "$GENMIRROR_CHANNEL" "$ARCH" "$GENMIRROR_KEY" \\
  >"$WORK/feather.conf"
"$FTR" sync
# Shared ports are the published, signature-verified aarch64 artifacts.
"$FTR" install --root "$STAGE" --arch "$ARCH" \\
  busybox dropbear sftp-server util-linux-prp e2fsprogs-prp wpa_supplicant peacock-splash \\
  ca-certificates openssl-prp curl-prp feather peacock-mkinitfs peacock-init-wrapper mkbootimg
# prp-gui/prpd/prp-runtime/prp-base are built here, not published.
"$FTR" install --root "$STAGE" --allow-unsigned \\
  "$REPO/prp-gui-0.1.0-$ARCH.feather" \\
  "$REPO/prpd-0.1.0-$ARCH.feather" \\
  "$REPO/prp-runtime-0.1.0-$ARCH.feather" \\
  "$REPO/prp-base-0.1.0-$ARCH.feather"'''
assert old_install in s, "assemble install anchor missing"
s = s.replace(old_install, new_install, 1)

old_kmod = '''if [[ -n "$KMOD_FEATHER" ]]; then
  tar -xzf "$KMOD_FEATHER" -C "$STAGE" --strip-components=1 'files/usr/lib/modules' 2>/dev/null \\
    && echo "assemble: modules <- $(basename "$KMOD_FEATHER")" \\
    || echo "assemble: WARN no usr/lib/modules in $(basename "$KMOD_FEATHER")" >&2
else
  echo "assemble: WARN no linux-${TARGET_NAME}-prp feather (no kernel modules)" >&2
fi'''
new_kmod = '''if [[ -n "$KMOD_FEATHER" ]]; then
  tar -xzf "$KMOD_FEATHER" -C "$STAGE" --strip-components=1 'files/usr/lib/modules' 2>/dev/null \\
    && echo "assemble: modules <- $(basename "$KMOD_FEATHER")" \\
    || echo "assemble: WARN no usr/lib/modules in $(basename "$KMOD_FEATHER")" >&2
elif [[ -d /usr/lib/modules ]]; then
  # The device kernel is a build_dep_package; its modules are unpacked in the
  # sandbox at /usr/lib/modules.
  mkdir -p "$STAGE/usr/lib/modules"
  cp -a /usr/lib/modules/. "$STAGE/usr/lib/modules/"
  echo "assemble: modules <- build_dep_package /usr/lib/modules"
else
  echo "assemble: WARN no linux-${TARGET_NAME}-prp feather and no /usr/lib/modules" >&2
fi'''
assert old_kmod in s, "assemble kmod anchor missing"
s = s.replace(old_kmod, new_kmod, 1)

p.write_text(s)
PY
}

build() {
  if [ ! -f Makefile ] || [ ! -f configs/xiaomi-daisy.env ]; then
    echo "Error: PRP sources not found after extraction"
    exit 1
  fi
  OUT_DIR="${OUT_DIR:-$(pwd)/out/xiaomi-daisy}"
  mkdir -p "$OUT_DIR"

  # The PRP kernel + busybox were ftr-installed into this chroot as build deps;
  # point PRP's build at those installed paths.
  export KERNEL_IMAGE="${KERNEL_IMAGE:-/boot/zImage}"
  export BUSYBOX_STATIC="${BUSYBOX_STATIC:-/usr/bin/busybox}"

  make initramfs TARGET=xiaomi-daisy OUT_DIR="$OUT_DIR"

  # MinKernel's Android boot path hands the whole kernel field to its legacy
  # LZ4 decoder. The PRP kernel is LZ4(Image) || DTB, and legacy LZ4 has no
  # end marker, so the DTB's first four bytes (d0 0d fe ed) would be read as
  # a ~3.99 GiB block length. MinKernel treats a zero-size block as EOS
  # (mk_lz4.c), so insert one before the DTB. Idempotent: a kernel that
  # already carries the sentinel is passed through unchanged.
  python3 - "$KERNEL_IMAGE" "$OUT_DIR/zImage.mk" <<'PY'
import sys
from pathlib import Path

src_path = Path(sys.argv[1])
dst_path = Path(sys.argv[2])
data = src_path.read_bytes()
fdt_magic = b"\xd0\x0d\xfe\xed"
lz4_magic = b"\x02\x21\x4c\x18"


def find_appended_dtb(buf):
    """Return the start of the FDT whose totalsize ends at buf's end."""
    end = len(buf)
    while True:
        idx = buf.rfind(fdt_magic, 0, end)
        if idx < 0:
            return None
        if idx + 8 <= len(buf):
            total = int.from_bytes(buf[idx + 4:idx + 8], "big")
            if 0x30 <= total and idx + total == len(buf):
                return idx
        end = idx


def lz4_legacy_terminated(buf):
    """Validate a complete legacy LZ4 stream; report a zero-block EOS."""
    if len(buf) < 4 or buf[:4] != lz4_magic:
        return None
    pos = 4
    while pos + 4 <= len(buf):
        size = int.from_bytes(buf[pos:pos + 4], "little")
        pos += 4
        if size == 0:
            return True if pos == len(buf) else None
        if pos + size > len(buf):
            return None
        pos += size
    return False if pos == len(buf) else None


dtb_off = find_appended_dtb(data)
if dtb_off is None:
    raise SystemExit(f"prp-kernel: no appended FDT in {src_path}")
lz4 = data[:dtb_off]
dtb = data[dtb_off:]
terminated = lz4_legacy_terminated(lz4)
if terminated is None:
    raise SystemExit(f"prp-kernel: malformed legacy LZ4 stream in {src_path}")
if not terminated:
    lz4 += b"\0\0\0\0"
out = lz4 + dtb
if len(out) > 32 * 1024 * 1024:
    raise SystemExit(f"prp-kernel: {len(out)} bytes exceeds MinKernel's 32 MiB cap")
dst_path.write_bytes(out)
print(f"prp-kernel: LZ4 {len(lz4)} B "
      f"({'EOS present' if terminated else 'EOS added'}) + DTB {len(dtb)} B "
      f"-> {len(out)} B")
PY
  export KERNEL_IMAGE="$OUT_DIR/zImage.mk"

  make bootimg TARGET=xiaomi-daisy OUT_DIR="$OUT_DIR"
  if [ ! -f "$OUT_DIR/prp-xiaomi-daisy-recovery.img" ]; then
    echo "Error: expected PRP boot image not found"
    exit 1
  fi
}

package() {
  OUT_DIR="${OUT_DIR:-$(pwd)/out/xiaomi-daisy}"
  mkdir -p "$pkgdir/usr/share/peacock/recovery"
  install -m 0644 "$OUT_DIR/prp-xiaomi-daisy-recovery.img" \
    "$pkgdir/usr/share/peacock/recovery/prp-xiaomi-daisy-recovery.img"
}
