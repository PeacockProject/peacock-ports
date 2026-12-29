#!/bin/sh
# Exercise the signed stages in a private mount namespace without running pacman.
set -eu
cd "$(dirname "$0")/.."
exec unshare -Urnmpf --mount-proc sh -eu <<'TEST'
# Locked host submounts cannot be rebound individually in a user namespace.
busybox mount -t tmpfs tmpfs /tmp
busybox mount -t sysfs sysfs /sys
busybox mount -t tmpfs tmpfs /dev
mkdir /dev/pts /dev/shm
busybox mount -t tmpfs tmpfs /dev/pts
busybox mount -t tmpfs tmpfs /dev/shm
busybox mount -t tmpfs tmpfs /run
mkdir -p /run/peacock/device
touch /run/peacock/device/drop-in /run/base-only
touch /dev/null
work=$(mktemp -d)
ROOT=$work/arch
mkdir -p "$ROOT/etc/pacman.d/gnupg" "$work/bin"
# Reproduce peacock-init's mounts below a root that isn't itself a mount.
mkdir -p "$ROOT/run" "$ROOT/dev"
busybox mount -o bind /run "$ROOT/run"
busybox mount -o bind /dev "$ROOT/dev"
check_cleanup() {
    test "$ROOT/run" -ef /run
    test "$ROOT/dev" -ef /dev
    test "$(grep -Fc " $ROOT" /proc/self/mountinfo)" = 2
}
for tool in mount umount mountpoint; do
    printf '#!/bin/sh\ntouch "%s/broken"\nexit 127\n' "$work" > "$work/bin/$tool"
    chmod +x "$work/bin/$tool"
done
PATH=$work/bin:$PATH
BP_DESKTOP_ID=plasma-mobile BP_DESKTOP_LABEL=Plasma BP_DM_SERVICE=sddm
BP_DESKTOP_MOBILE=1 BP_DESKTOP_SESSION=plasma-mobile ANS_pkg_devtools=true
bp_progress() { :; }
bp_log() { :; }
bp_fail() { echo "$*" >&2; exit 1; }
run_in_target() {
    if [ "$1" = /bin/sh ] && [ "$2" = -ec ]; then
        touch "$work/policy"
    fi
    if [ "$1" = systemctl ] && [ "$2" = enable ]; then
        echo "$3" >> "$work/services"
        [ "$3" != "${reject:-}" ] || return 1
    fi
    if [ "$1" = pacman ]; then
        if [ -d /run/peacock/device ]; then
            test "$ROOT/run/peacock/device/drop-in" -ef /run/peacock/device/drop-in || exit 6
        fi
        test ! -e "$ROOT/run/base-only" || exit 7
        test "$ROOT/dev/null" -ef /dev/null || exit 8
        if [ "$stage" = desktop ] && [ "$2" = -Syu ]; then
            test "$*" = "pacman -Syu --noconfirm --needed sudo" || exit 5
            touch "$work/upgrade"
        fi
        for d in "" /proc /dev /sys /dev/pts /dev/shm; do
            grep -Fq " $ROOT$d " /proc/self/mountinfo || exit 2
        done
        touch "$work/ran"
        return "$fail"
    fi
    return 0
}
for stage in desktop mobile packages; do
    list=$ROOT/etc/pacman.d/mirrorlist
    cat >"$list" <<'LIST'
Server = http://mirror.archlinuxarm.org/$arch/$repo
# Server = http://mirror.archlinuxarm.org/$arch/$repo
Server = https://custom.example/$arch/$repo
LIST
    for fail in 0 1; do
        echo "Testing $stage with simulated pacman exit $fail"
        # A resumed transaction may already have the self-bind.
        if [ "$fail" = 1 ]; then busybox mount -o bind "$ROOT" "$ROOT"; fi
        rc=0
        (trap - EXIT; . "./blueprints/arch/$stage.sh") || rc=$?
        if [ "$stage" = mobile ]; then test "$rc" = 0; else test "$rc" = "$fail"; fi
        if [ "$stage" != mobile ]; then
            test "$(grep -c '^Server = https://.*\.mirror\.archlinuxarm\.org/' "$list")" = 3
            grep -Fqx 'Server = https://custom.example/$arch/$repo' "$list"
            grep -Fqx '# Server = http://mirror.archlinuxarm.org/$arch/$repo' "$list"
            if grep -q '^Server = http://' "$list"; then exit 4; fi
        fi
        test -f "$work/ran"
        rm "$work/ran"
        test ! -e "$work/broken"
        if [ "$fail" = 1 ]; then busybox umount "$ROOT"; fi
        check_cleanup
    done
done
for svc in NetworkManager bluetooth ModemManager; do
    grep -Fxq "$svc.service" "$work/services"
done
stage=desktop fail=0 reject=bluetooth.service
if (. ./blueprints/arch/desktop.sh); then exit 9; fi
check_cleanup
unset reject
# A resumed setup with a visible overlay must leave existing mounts intact.
busybox umount "$ROOT/dev"
busybox umount "$ROOT/run"
busybox mount -o bind "$ROOT" "$ROOT"
mkdir -p "$ROOT/run/peacock/device"
busybox mount -o bind /run/peacock/device "$ROOT/run/peacock/device"
(. ./blueprints/arch/desktop.sh)
test "$ROOT/run/peacock/device" -ef /run/peacock/device
busybox umount "$ROOT/run/peacock/device"
busybox umount "$ROOT"
# Console-only setup without a device overlay still installs sudo and its policy.
mv /run/peacock/device /run/peacock/device.off
rm -f "$work/upgrade" "$work/policy" "$work/services"
stage=desktop fail=0 BP_DESKTOP_ID=""
(. ./blueprints/arch/desktop.sh)
test -f "$work/upgrade"
test -f "$work/policy"
test ! -e "$work/services"
TEST
