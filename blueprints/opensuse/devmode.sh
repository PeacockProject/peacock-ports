#!/bin/sh
# Keep consent in the base, outside the guest and the shared /run mount.
case "${ROOT%/}" in
    */flavors/opensuse) base=${ROOT%/}; base=${base%/flavors/*} ;;
    *) [ "${ANS_dev_mode:-false}" != true ] || bp_fail "Dev mode requires an installed Peacock base"
       return 0 ;;
esac
state="$base/var/lib/peacock/oobe/opensuse"
if [ "${ANS_dev_mode:-false}" = true ]; then
    [ -x "$base/sbin/peacock-devssh" ] || bp_fail "Update peacock-netdbg to enable Dev mode"
    mkdir -p "$state" && printf 'enabled\n' > "$state/dev-mode" || bp_fail "Cannot enable Dev mode"
else
    rm -f "$state/dev-mode" || bp_fail "Cannot disable Dev mode"
fi
