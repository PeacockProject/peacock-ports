#!/bin/sh
set -u
run_in_target sh -c "grep -qxF '$ANS_locale UTF-8' /etc/locale.gen 2>/dev/null || echo '$ANS_locale UTF-8' >> /etc/locale.gen; locale-gen" || bp_fail "locale-gen failed"
printf 'LANG=%s\n' "$ANS_locale" | run_in_target tee /etc/locale.conf >/dev/null
bp_log "locale -> $ANS_locale"
