# shellcheck shell=sh
# validation-xiaomi-daisy — standalone hardware-validation boot.img for daisy.
#
# prepare() extracts the pinned PRP tree (the initramfs/rootfs assembly and
# session launcher are reused verbatim) and adapts it to the package sandbox:
#   - shared ports come from genmirror as signed aarch64 feathers
#   - kernel modules come from the regular linux-xiaomi-daisy build dep
#   - /etc/prp/capabilities.toml is baked into the initramfs
# build() cross-compiles the standalone validation UI, appends the regular
# daisy DTB to the LZ4 kernel payload, then runs PRP's initramfs/bootimg make
# targets. No PRP GUI source is built or executed.

prepare() {
  default_prepare

  # PRP smoke-tests the cross-built busybox by executing it, which needs
  # qemu-aarch64. The x86_64 image chroot does not carry qemu; the busybox
  # build dep is already a verified static aarch64 ELF, so fall back to a
  # file(1) arch check when no emulator is available.
  if ! grep -q 'No emulator for a cross-arch binary' scripts/build-initramfs.sh; then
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
  fi

  # PRP's upstream feather assembly assumes a sibling Peacock/feather/ports
  # checkout and rebuilds the shared ports with the Peacock CLI. Inside this
  # package sandbox there is no such checkout (and no host Peacock); the shared
  # ports are published, signed aarch64 packages in genmirror. Install those
  # verified artifacts directly, keep the locally built prp-gui/prp-runtime/
  # prp-base packages unsigned, and stage the regular kernel modules from the
  # build dep instead of looking for a PRP-trimmed kernel feather.
  if ! grep -q 'This runs inside the Peacock package sandbox' scripts/assemble-rootfs-feather.sh; then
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

# The validation binary is built by build() into the exact path the assembler
# packs; never let PRP's GUI build step rebuild/overwrite it.
old_gui = '''echo "assemble: packing prp-gui …"
"$SCRIPT_DIR/build-gui.sh" "$CFG" "$OUT_DIR"
GUI_BIN="$OUT_DIR/tools/gui-out/$ARCH/prp-gui"'''
new_gui = '''echo "assemble: packing prp-gui …"
# build() cross-compiled the standalone validation UI to this exact path.
# Do NOT run PRP's build-gui.sh: it would overwrite prp-gui with the PRP GUI.
GUI_BIN="$OUT_DIR/tools/gui-out/$ARCH/prp-gui"'''
assert old_gui in s, "assemble gui anchor missing"
s = s.replace(old_gui, new_gui, 1)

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
  busybox dropbear util-linux-prp e2fsprogs-prp wpa_supplicant peacock-splash \\
  ca-certificates openssl-prp curl-prp feather peacock-mkinitfs peacock-init-wrapper mkbootimg
# prp-gui/prp-runtime/prp-base are built here, not published.
"$FTR" install --root "$STAGE" --allow-unsigned \\
  "$REPO/prp-gui-0.1.0-$ARCH.feather" \\
  "$REPO/prp-runtime-0.1.0-$ARCH.feather" \\
  "$REPO/prp-base-0.1.0-$ARCH.feather"'''
assert old_install in s, "assemble install anchor missing"
s = s.replace(old_install, new_install, 1)

old_kmod = '''KMOD_FEATHER=$(ls -1 "$PKG_STORE/linux-${TARGET_NAME}-prp-"*"-$ARCH.feather" 2>/dev/null | head -1 || true)
if [[ -n "$KMOD_FEATHER" ]]; then
  tar -xzf "$KMOD_FEATHER" -C "$STAGE" --strip-components=1 'files/usr/lib/modules' 2>/dev/null \\
    && echo "assemble: modules <- $(basename "$KMOD_FEATHER")" \\
    || echo "assemble: WARN no usr/lib/modules in $(basename "$KMOD_FEATHER")" >&2
else
  echo "assemble: WARN no linux-${TARGET_NAME}-prp feather (no kernel modules)" >&2
fi'''
new_kmod = '''# The validation image always boots the regular device kernel (the build dep
# linux-${TARGET_NAME}), never the PRP-trimmed kernel. Its modules are unpacked
# in this chroot at /usr/lib/modules (usrmerged /lib/modules).
if [[ -d /usr/lib/modules ]]; then
  mkdir -p "$STAGE/usr/lib/modules"
  cp -a /usr/lib/modules/. "$STAGE/usr/lib/modules/"
  echo "assemble: modules <- build_dep linux-${TARGET_NAME} /usr/lib/modules"
elif [[ -d /lib/modules ]]; then
  mkdir -p "$STAGE/usr/lib/modules"
  cp -a /lib/modules/. "$STAGE/usr/lib/modules/"
  echo "assemble: modules <- build_dep linux-${TARGET_NAME} /lib/modules"
else
  echo "assemble: WARN no kernel modules in the build chroot" >&2
fi'''
assert old_kmod in s, "assemble kmod anchor missing"
s = s.replace(old_kmod, new_kmod, 1)

p.write_text(s)
PY
  fi

  # Bake the device capability map into the initramfs. This is what the UI
  # reads at /etc/prp/capabilities.toml; it is not part of PRP itself.
  install -D -m 0644 capabilities.toml initramfs/rootfs/etc/prp/capabilities.toml
}

build() {
  if [ ! -f Makefile ] || [ ! -f configs/xiaomi-daisy.env ]; then
    echo "Error: PRP sources not found after extraction"
    exit 1
  fi
  OUT_DIR="${OUT_DIR:-$(pwd)/out/xiaomi-daisy}"
  mkdir -p "$OUT_DIR"

  # Standalone validation UI -> $OUT_DIR/tools/gui-out/aarch64/prp-gui.
  # PRP's assemble script packs that exact path as the prp-gui feather.
  bash ./build-gui-aarch64.sh "$PWD" "$OUT_DIR" "${ZIG_TARGET:-aarch64-linux-musl}"

  KERNEL_SRC="${VALIDATION_KERNEL:-/boot/zImage}"
  DTB_SRC="${VALIDATION_DTB:-/boot/dtbs/qcom/msm8953-xiaomi-daisy.dtb}"
  [ -f "$KERNEL_SRC" ] || { echo "Error: regular kernel missing: $KERNEL_SRC"; exit 1; }
  [ -f "$DTB_SRC" ] || { echo "Error: daisy DTB missing: $DTB_SRC"; exit 1; }

  # MinKernel hands the whole kernel field to its legacy LZ4 decoder, so the
  # zImage must be LZ4(Image) || zero-size EOS block || DTB. The regular
  # linux-xiaomi-daisy package stages the kernel and DTB separately, so join
  # them here (the PRP package instead consumes an already-joined zImage-prp).
  python3 - "$KERNEL_SRC" "$DTB_SRC" "$OUT_DIR/zImage.validation" <<'PY'
import sys
from pathlib import Path

src_path = Path(sys.argv[1])
dtb_path = Path(sys.argv[2])
dst_path = Path(sys.argv[3])
data = src_path.read_bytes()
dtb = dtb_path.read_bytes()
fdt_magic = b"\xd0\x0d\xfe\xed"
lz4_magic = b"\x02\x21\x4c\x18"

if not data.startswith(lz4_magic):
    raise SystemExit(f"validation-kernel: {src_path} is not a legacy LZ4 zImage")
if not dtb.startswith(fdt_magic):
    raise SystemExit(f"validation-kernel: {dtb_path} is not a flattened device tree")

# Defensive: if the packaged kernel already carries an appended FDT, split it
# off before validating/terminating the LZ4 stream.
idx = data.rfind(fdt_magic)
if idx >= 0 and idx + 8 <= len(data):
    total = int.from_bytes(data[idx + 4:idx + 8], "big")
    if 0x30 <= total and idx + total == len(data):
        data = data[:idx]

pos = 4
terminated = False
while pos + 4 <= len(data):
    size = int.from_bytes(data[pos:pos + 4], "little")
    pos += 4
    if size == 0:
        if pos != len(data):
            raise SystemExit("validation-kernel: data after LZ4 EOS block")
        terminated = True
        break
    if pos + size > len(data):
        raise SystemExit("validation-kernel: malformed legacy LZ4 stream")
    pos += size
if pos != len(data):
    raise SystemExit("validation-kernel: truncated legacy LZ4 stream")

if not terminated:
    data += b"\0\0\0\0"
out = data + dtb
if len(out) > 32 * 1024 * 1024:
    raise SystemExit(f"validation-kernel: {len(out)} bytes exceeds MinKernel's 32 MiB cap")
dst_path.write_bytes(out)
print(f"validation-kernel: LZ4 {len(data)} B "
      f"({'EOS present' if terminated else 'EOS added'}) + DTB {len(dtb)} B "
      f"-> {len(out)} B")
PY
  export KERNEL_IMAGE="$OUT_DIR/zImage.validation"
  export BUSYBOX_STATIC="${BUSYBOX_STATIC:-/usr/bin/busybox}"

  make initramfs TARGET=xiaomi-daisy OUT_DIR="$OUT_DIR"
  make bootimg TARGET=xiaomi-daisy OUT_DIR="$OUT_DIR"

  if [ ! -f "$OUT_DIR/prp-xiaomi-daisy-recovery.img" ]; then
    echo "Error: expected boot image not found"
    exit 1
  fi
  mv -f "$OUT_DIR/prp-xiaomi-daisy-recovery.img" \
        "$OUT_DIR/validation-xiaomi-daisy.img"
}

package() {
  OUT_DIR="${OUT_DIR:-$(pwd)/out/xiaomi-daisy}"
  mkdir -p "$pkgdir/usr/share/peacock/recovery"
  install -m 0644 "$OUT_DIR/validation-xiaomi-daisy.img" \
    "$pkgdir/usr/share/peacock/recovery/validation-xiaomi-daisy.img"
}
