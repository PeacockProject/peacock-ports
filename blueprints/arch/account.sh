#!/bin/sh
set -u

# peacock-admin gates the L1 ftr-agent socket (root:peacock-admin, 0660). The
# gid must match the base's /etc/group, so pin it rather than letting the
# distro pick one.
run_in_target groupadd -f -g 5000 peacock-admin || bp_fail "could not create the peacock-admin group"

# Resumable: the stage may be retried after a later failure, and useradd would
# abort if the account already exists.
if ! run_in_target id -u "$ANS_user" >/dev/null 2>&1; then
	run_in_target useradd -m -G wheel,peacock-admin "$ANS_user" || bp_fail "useradd failed"
fi
printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd || bp_fail "chpasswd failed"
bp_log "account $ANS_user created"
