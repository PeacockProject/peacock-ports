#!/bin/sh
set -u

# peacock-admin gates the L1 ftr-agent socket (root:peacock-admin, 0660). The
# gid must match the base's /etc/group, so pin it rather than letting the
# distro pick one.
run_in_target groupadd -f -g 5000 peacock-admin || bp_fail "could not create the peacock-admin group"

# The Arch Linux ARM rootfs ships a stock 'alarm' account (uid 1000, password
# 'alarm', member of wheel). It is not ours and would otherwise remain a
# known-credential sudo login next to the OOBE user. Remove it before useradd
# so the OOBE user gets the conventional uid 1000 on a fresh install. Skip it
# only if the admin deliberately chose that name for themselves.
if [ "$ANS_user" != "alarm" ] && run_in_target id -u alarm >/dev/null 2>&1; then
	if ! run_in_target userdel -r alarm >/dev/null 2>&1; then
		# The home directory may already be gone; removing the account
		# is what matters.
		run_in_target userdel alarm >/dev/null 2>&1 || true
	fi
	if run_in_target id -u alarm >/dev/null 2>&1; then
		bp_fail "could not remove the stock alarm account"
	fi
	# userdel leaves the user's primary group behind. groupdel refuses if
	# another account still uses it as its primary group, which is the
	# correct outcome; otherwise drop the stock group too.
	run_in_target groupdel alarm >/dev/null 2>&1 || true
	bp_log "removed the stock ALARM account"
fi

# Resumable: the stage may be retried after a later failure, and useradd would
# abort if the account already exists.
if ! run_in_target id -u "$ANS_user" >/dev/null 2>&1; then
	run_in_target useradd -m -G wheel,peacock-admin "$ANS_user" || bp_fail "useradd failed"
else
	run_in_target usermod -aG wheel,peacock-admin "$ANS_user" || bp_fail "could not restore admin groups"
fi
printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd || bp_fail "chpasswd failed"
bp_log "account $ANS_user created"
