#!/bin/sh
# Alpine account stage.
#
# It carries a second job: because nothing `requires` it, this is the FIRST OOBE stage to run, and
# so it is where the guest's core package set is (re)installed. That is deliberate — prep-base.sh
# already tried during the PRP install, but the install phase runs out of PRP whose busybox has no
# `chroot` symlink, so it may not have been able to run apk at all. Here the runner's own
# run_in_target (chroot "$ROOT") is guaranteed to work and the base is online. `apk add` on an
# already-installed package is a no-op, so running it twice costs nothing, and folding it into an
# existing stage keeps the wizard screens identical to every other flavor's.
#
# Provided by the runner: $ANS_user $ANS_pass, run_in_target, bp_log/bp_progress/bp_fail, $ROOT.
set -u

# The runner chroots into the flavor, so the flavor needs its own resolver config. The base is
# online at this point — hand it its DNS. Never write THROUGH a symlink into a /run the guest
# doesn't have.
[ -L "$ROOT/etc/resolv.conf" ] && rm -f "$ROOT/etc/resolv.conf"
cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || true

bp_progress 10
bp_log "installing the Alpine base package set (openrc, shadow, tzdata, sudo)"
# Older recovery installs may have put a doas wrapper at /usr/bin/sudo.
if run_in_target apk info -e doas-sudo-shim >/dev/null 2>&1; then
    run_in_target apk del doas-sudo-shim || bp_fail "could not remove the old sudo shim"
fi
run_in_target apk add --no-cache alpine-base openrc openrc-init busybox-openrc \
	busybox-mdev-openrc udev-init-scripts-openrc eudev eudev-openrc util-linux \
	agetty-openrc shadow tzdata sudo ca-certificates musl-locales \
	dbus dbus-openrc || bp_fail "apk add of the base package set failed (network?)"
bp_progress 50

# wheel is Alpine's admin group and ships in the minirootfs, but don't assume a future seed keeps
# it. (No `getent` on busybox — read the file.)
grep -q '^wheel:' "$ROOT/etc/group" 2>/dev/null || run_in_target addgroup wheel \
	|| bp_fail "could not create the wheel group"

# peacock-admin gates the L1 ftr-agent socket (root:peacock-admin, 0660). The
# gid must match the base's /etc/group, so pin it rather than letting the
# distro pick one.
grep -q '^peacock-admin:' "$ROOT/etc/group" 2>/dev/null || run_in_target addgroup -g 5000 peacock-admin \
	|| bp_fail "could not create the peacock-admin group"

# shadow's useradd is installed above; fall back to busybox adduser if it somehow isn't, so a
# failed package step can't leave the device with no account at all. Retries are normal (the
# wizard may re-run this stage), so an existing account is success, not "useradd failed".
if grep -q "^$ANS_user:" "$ROOT/etc/passwd" 2>/dev/null; then
	bp_log "account $ANS_user already exists; updating groups/password"
elif run_in_target test -x /usr/sbin/useradd; then
	run_in_target useradd -m -s /bin/sh "$ANS_user" || bp_fail "useradd failed"
else
	run_in_target adduser -D -s /bin/sh "$ANS_user" || bp_fail "adduser failed"
fi
# Secondary groups in a separate call so either shadow's usermod or busybox's addgroup can do it.
run_in_target sh -c "usermod -aG wheel,peacock-admin '$ANS_user' 2>/dev/null || { addgroup '$ANS_user' wheel; addgroup '$ANS_user' peacock-admin; }" \
	|| bp_fail "could not add $ANS_user to wheel/peacock-admin"

printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd || bp_fail "chpasswd failed"
bp_progress 80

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
