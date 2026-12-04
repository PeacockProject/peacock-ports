#!/bin/sh
# peacock-init post-install: ensure the base has a minimal account database.
#
# This used to ship as package files. Every peacock-init upgrade then
# overwrote the live /etc/passwd, /etc/shadow, and /etc/group, re-locking
# root after the dev-only peacock-netdbg helper had blanked it for headless
# SSH. Create only missing files and entries; never rewrite an existing
# account. The flavor has its own full account DB under /flavors/<name>.
set -eu

root="${FEATHER_PREFIX:-/}"
root="${root%/}"
etc="${root}/etc"
mkdir -p "$etc"

# Create a file with the given mode only when it is absent. A live system's
# existing modes are left alone (netdbg, the admin, or a hardening pass may
# have changed them intentionally).
ensure_file() {
	file=$1
	mode=$2
	if [ ! -e "$file" ]; then
		: >"$file"
		chmod "$mode" "$file"
	fi
}

# Append an entry only when its key is absent. The key is the first
# colon-separated field (root, peacock-admin).
ensure_line() {
	file=$1
	key=$2
	line=$3
	grep -q "^${key}:" "$file" 2>/dev/null || printf '%s\n' "$line" >>"$file"
}

ensure_file "$etc/passwd" 0644
ensure_file "$etc/shadow" 0640
ensure_file "$etc/group" 0644

# root is LOCKED by default ("!" in shadow); peacock-netdbg blanks it for
# dev headless SSH. Keep the locked default only for a fresh base.
ensure_line "$etc/passwd" root 'root:x:0:0:root:/root:/bin/sh'
ensure_line "$etc/shadow" root 'root:!:19000:0:99999:7:::'
ensure_line "$etc/group" root 'root:x:0:'

# peacock-admin (gid 5000) gates the ftr-agent socket (root:peacock-admin,
# 0660). The flavor account blueprints create the same group/gid, so an L2
# user in peacock-admin can connect to the broker. Keep this in sync with
# AGENT_ADMIN_GID in feather/src/agent.c.
ensure_line "$etc/group" peacock-admin 'peacock-admin:x:5000:'
