#!/bin/sh
# Void account stage.
#
# Void's base-container-full rootfs already ships shadow, sudo, tzdata, glibc-locales and
# ca-certificates, so unlike Alpine there is no bootstrap to do. This stage is deliberately
# local-only: it refreshes the guest's resolver and creates the account without touching the
# network. Everything package-related (including the xbps self-update a dated rootfs needs) lives
# in the desktop stage, so account creation cannot stall on a slow or offline mirror.
#
# Provided by the runner: $ANS_user $ANS_pass, run_in_target, bp_log/bp_progress/bp_fail, $ROOT.
set -u

# The runner chroots into the flavor, so the flavor needs its own resolver config. The base is
# online at this point — hand it its DNS. Never write THROUGH a symlink into a /run the guest
# doesn't have.
[ -L "$ROOT/etc/resolv.conf" ] && rm -f "$ROOT/etc/resolv.conf"
cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || true

bp_progress 40

# wheel is Void's admin group and exists in the rootfs (gid 4); don't assume a future rootfs keeps
# it. Void has full coreutils, so getent is available here.
run_in_target getent group wheel >/dev/null 2>&1 || run_in_target groupadd wheel \
	|| bp_fail "could not create the wheel group"

# peacock-admin gates the L1 ftr-agent socket (root:peacock-admin, 0660). The
# gid must match the base's /etc/group, so pin it rather than letting the
# distro pick one.
run_in_target getent group peacock-admin >/dev/null 2>&1 || run_in_target groupadd -g 5000 peacock-admin \
	|| bp_fail "could not create the peacock-admin group"

# bash is the rootfs's interactive shell of choice and is already installed.
# Resumable: Retry can re-run this stage after a later failure, and useradd
# aborts if the account already exists.
if ! run_in_target id -u "$ANS_user" >/dev/null 2>&1; then
	run_in_target useradd -m -G wheel,peacock-admin -s /bin/bash "$ANS_user" || bp_fail "useradd failed"
else
	run_in_target usermod -aG wheel,peacock-admin "$ANS_user" || bp_fail "could not restore admin groups"
fi
printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd || bp_fail "chpasswd failed"
bp_progress 75

if ! run_in_target test -x /usr/bin/sudo; then
    run_in_target xbps-install -Sy sudo || bp_fail "installing sudo failed"
fi
# Validate before activating the drop-in. A dot keeps the temporary file
# out of sudoers.d processing, including during a setup retry.
run_in_target /bin/sh -ec '
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    test -x /usr/bin/sudo
    test -u /usr/bin/sudo
    mkdir -p /etc/sudoers.d
    policy=/etc/sudoers.d/10-peacock-wheel
    tmp=$(mktemp "$policy.XXXXXX")
    trap "rm -f $tmp" EXIT
    printf "%s\n" "%wheel ALL=(ALL:ALL) PASSWD: ALL" > "$tmp"
    chmod 0440 "$tmp"
    visudo -cf "$tmp"
    mv -f "$tmp" "$policy"
    visudo -c
' || bp_fail "Could not configure password-required sudo for wheel"

bp_progress 100
bp_log "account $ANS_user created (wheel, sudo)"
