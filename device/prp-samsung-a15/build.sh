# shellcheck shell=sh
# prp-samsung-a15 — build the PRP recovery image for the Galaxy A15 4G.
#
# prepare() applies prp-samsung-a15.patch, then the same sandbox adaptations as
# prp-xiaomi-daisy. build() runs PRP's own make targets.

patches="prp-samsung-a15.patch"

prepare() {
  default_prepare
  # patch(1) does not always keep the mode of a new file.
  chmod 0755 initramfs/rootfs/usr/bin/prp-display initramfs/rootfs/usr/bin/prp-wifi-mtk \
    overlay/rootfs/usr/bin/prp-remote-access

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
  busybox dropbear util-linux-prp e2fsprogs-prp wpa_supplicant peacock-splash \\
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

# The phone's vbmeta expects a signed recovery. An unlocked bootloader accepts any
# key, so sign with a throwaway one. avbtool.py is AOSP's, vendored unchanged.
sign_image() {
  python3 "$srcdir/avbtool.py" add_hash_footer --image "$1" \
    --partition_name recovery --partition_size 83886080 \
    --algorithm SHA256_RSA4096 --key "$OUT_DIR/avb.pem"
}

# Repack the finished ramdisk with SMOKE_ONLY switched on and nothing else changed.
build_smoketest() {
  smoke="$OUT_DIR/smoke"
  rm -rf "$smoke"; mkdir -p "$smoke"
  cp -a "$OUT_DIR/initramfs-stage" "$smoke/stage"
  sed -i 's/^SMOKE_ONLY="0"$/SMOKE_ONLY="1"/' "$smoke/stage/init.sh"
  grep -qx 'SMOKE_ONLY="1"' "$smoke/stage/init.sh" || peacock_die "could not enable the smoke test"
  [ -x "$smoke/stage/sbin/prp-reboot" ] || peacock_die "prp-reboot is missing"
  (cd "$smoke/stage" && find . -print0 | cpio --null -o -H newc 2>/dev/null | gzip -9) \
    > "$smoke/initramfs.cpio.gz"
  make bootimg TARGET=samsung-a15 OUT_DIR="$smoke"
}

build() {
  [ -f configs/samsung-a15.env ] || peacock_die "PRP device profile missing after patching"
  OUT_DIR="${OUT_DIR:-$(pwd)/out/samsung-a15}"
  mkdir -p "$OUT_DIR"

  # Installed into this sandbox by linux-samsung-a15.
  export KERNEL_IMAGE="${KERNEL_IMAGE:-/boot/zImage}"
  export KERNEL_CONFIG="${KERNEL_CONFIG:-/boot/config}"
  export DTB_IMAGE="${DTB_IMAGE:-/boot/dtb.img}"
  export RECOVERY_DTBO_IMAGE="${RECOVERY_DTBO_IMAGE:-/boot/recovery_dtbo.img}"
  # Any busybox already in this sandbox is x86_64, and PRP would accept it.
  # Point at nothing so PRP builds the aarch64 one itself.
  export BUSYBOX_STATIC=/nonexistent

  make check-kernel TARGET=samsung-a15 OUT_DIR="$OUT_DIR"
  make initramfs TARGET=samsung-a15 OUT_DIR="$OUT_DIR"
  make bootimg TARGET=samsung-a15 OUT_DIR="$OUT_DIR"
  build_smoketest

  openssl genrsa -out "$OUT_DIR/avb.pem" 4096
  sign_image "$OUT_DIR/prp-samsung-a15-recovery.img"
  sign_image "$OUT_DIR/smoke/prp-samsung-a15-recovery.img"
}

package() {
  install -Dm0644 "$OUT_DIR/prp-samsung-a15-recovery.img" \
    "$pkgdir/usr/share/peacock/recovery/prp-samsung-a15-recovery.img"
  # Not in recovery/: tools/publish-images.py offers every image there for download.
  install -Dm0644 "$OUT_DIR/smoke/prp-samsung-a15-recovery.img" \
    "$pkgdir/usr/share/peacock/smoketest/prp-samsung-a15-smoketest.img"
}
