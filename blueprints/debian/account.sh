#!/bin/sh
# Debian account stage. OOBE phase: $ROOT is the flavor root, so run_in_target = chroot into Debian.
#
# Two Debian-isms the Arch script doesn't cover:
#   * the admin group is `sudo`, not `wheel`;
#   * membership alone grants nothing — it only matters because sudo is installed and its sudoers
#     carries a rule for the group. So we make sure sudo exists and we write our OWN rule rather
#     than trusting whatever /etc/sudoers the image happened to ship.
set -u

# apt-get in a chroot has no init to talk to: policy-rc.d exiting 101 is the documented way to tell
# every maintainer script "do not start this service". Only needed on the install path below.
apt_guard_on() {
	run_in_target sh -c 'printf "#!/bin/sh\nexit 101\n" > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d'
}
apt_guard_off() { run_in_target rm -f /usr/sbin/policy-rc.d 2>/dev/null || true; }

run_in_target getent group sudo >/dev/null 2>&1 || run_in_target groupadd sudo \
	|| bp_fail "could not create the sudo group"

# peacock-admin gates the L1 ftr-agent socket (root:peacock-admin, 0660). The
# gid must match the base's /etc/group, so pin it rather than letting the
# distro pick one.
run_in_target getent group peacock-admin >/dev/null 2>&1 || run_in_target groupadd -g 5000 peacock-admin \
	|| bp_fail "could not create the peacock-admin group"

# Desktop hardware access lives in supplementary groups on Debian; add only the ones this image
# actually defines so a missing group can't fail the whole useradd.
groups="sudo,peacock-admin"
for g in audio video input render plugdev netdev bluetooth; do
	run_in_target getent group "$g" >/dev/null 2>&1 && groups="$groups,$g"
done

# Resumable: Retry can re-run this stage after a later failure, and useradd
# aborts if the account already exists.
if ! run_in_target id -u "$ANS_user" >/dev/null 2>&1; then
	run_in_target useradd -m -s /bin/bash -G "$groups" "$ANS_user" || bp_fail "useradd failed"
else
	run_in_target usermod -aG sudo,peacock-admin "$ANS_user" || bp_fail "could not restore admin groups"
fi
printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd || bp_fail "chpasswd failed"

if ! run_in_target test -x /usr/bin/sudo; then
	bp_log "sudo missing from the base image — installing it"
	apt_guard_on
	run_in_target env DEBIAN_FRONTEND=noninteractive apt-get update >/dev/null 2>&1 \
		|| { apt_guard_off; bp_fail "apt-get update failed (no network?)"; }
	run_in_target env DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends install sudo \
		|| { apt_guard_off; bp_fail "installing sudo failed"; }
	apt_guard_off
fi

# Validate before activating the drop-in. A dot keeps the temporary file
# out of sudoers.d processing, including during a setup retry.
run_in_target /bin/sh -ec '
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    test -x /usr/bin/sudo
    test -u /usr/bin/sudo
    mkdir -p /etc/sudoers.d
    policy=/etc/sudoers.d/90-peacock-admin
    tmp=$(mktemp "$policy.XXXXXX")
    trap "rm -f $tmp" EXIT
    printf "%s\n" "%sudo ALL=(ALL:ALL) PASSWD: ALL" > "$tmp"
    chmod 0440 "$tmp"
    visudo -cf "$tmp"
    mv -f "$tmp" "$policy"
    visudo -c
' || bp_fail "Could not configure password-required sudo for sudo"

bp_log "account $ANS_user created (admin via the sudo group)"
