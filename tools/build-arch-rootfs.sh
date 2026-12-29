#!/usr/bin/env bash
# Build a Peacock Arch ARM userspace from a trusted generic image without
# executing guest code. Requires bsdtar and pacman on the build host.
# Usage: tools/build-arch-rootfs.sh arch-base.tar.gz arch-userspace.tar.gz [trusted-sha256]
set -euo pipefail
export LC_ALL=C.UTF-8
src=${1:?expected input archive}
out=${2:?expected output archive}
digest=${3:-3cf5764fb6fec7bffdff98787e52ccd15d5d6390a2496c7028d7c4950404c56a}
[[ ! -e $out ]] || { echo "Output already exists: $out" >&2; exit 1; }
[[ $(sha256sum "$src" | cut -d' ' -f1) == "$digest" ]] || { echo "Source digest mismatch" >&2; exit 1; }
work=$(mktemp -d)
trap 'chmod -R u+rwX "$work"; rm -rf "$work"' EXIT
mkdir "$work/root"
printf '[options]\nArchitecture = aarch64\n' >"$work/pacman.conf"
bsdtar -xf "$src" -C "$work" ./var/lib/pacman/local
db=$work/var/lib/pacman
pm=(pacman --config "$work/pacman.conf" --dbpath "$db")
"${pm[@]}" -Dk
"${pm[@]}" -Qq >"$work/original"
grep -E '^(linux-aarch64|linux-firmware(-.*)?|mkinitcpio(-busybox)?)$' "$work/original" >"$work/remove"
mapfile -t targets <"$work/remove"
# Have libalpm reject a removal that breaks a retained package. Use only
# exact targets, never recursive orphan removal or forced dependencies.
"${pm[@]}" -Rp --print-format '%n' "${targets[@]}" >"$work/plan"
diff -u <(sort "$work/remove") <(sort "$work/plan")

# Copy archive entries directly to preserve numeric owners, hard links and
# capabilities. Exclude package records and their non-directory files only.
# The kernel's post_remove and depmod would normally clean generated files.
{
    printf '%s\n' './boot/initramfs-linux.img' './boot/initramfs-linux-fallback.img' './usr/lib/modules/*'
    for dir in "$db"/local/*/; do
        name=$(sed -n '2p' "$dir/desc")
        grep -Fxq "$name" "$work/remove" || continue
        printf './var/lib/pacman/local/%s\n' "$(basename "$dir")"
        awk '/^%FILES%$/{files=1;next} /^$/{exit} files && !/\/$/ && !/^usr\/lib\/(firmware|modules)\// && !/^boot\/dtbs\// {print "./"$0}' "$dir/files"
    done
    printf '%s\n' './usr/lib/firmware/*' './boot/dtbs'
} >"$work/exclude"
bsdtar --format pax --options 'gzip:!timestamp' -czf "$work/result.tar.gz" -X "$work/exclude" "@$src"
bsdtar -xf "$work/result.tar.gz" -C "$work/root"
root=$work/root
check=(pacman --config "$work/pacman.conf" --root "$root" --dbpath "$root/var/lib/pacman")
"${check[@]}" -Dk
"${check[@]}" -Qq >"$work/actual"
diff -u <(grep -Fxv -f "$work/remove" "$work/original") "$work/actual"
"${check[@]}" -Qk >"$work/files" || { grep -v ' 0 missing files' "$work/files" >&2; exit 1; }
for path in boot usr/lib/firmware usr/lib/modules; do
    [[ ! -d $root/$path || -z $(ls -A "$root/$path") ]] || { echo "Unexpected $path payload" >&2; exit 1; }
done
mv "$work/result.tar.gz" "$out"
sha256sum "$out"
