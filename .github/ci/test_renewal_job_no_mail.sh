#!/usr/bin/env bash
# Checks the renewal job that patches/fix-caddy-renewal.sh writes, on a box with no `mail` command (ops #2523).
# Before: the job's last step is a loop that calls `mail`. With no `mail` on the box the loop ends with status 127
# ("command not found"), so a good renewal looked like a failed run to systemd. The alert for a missing certificate
# printed the same error. Now the job sends an alert only when `mail` exists, and writes one plain line to its log when
# it does not. The renewal steps are not changed.
#   1. No `mail`, good run: status 0, one plain log line, new keystore in place, TAK Server restarted, no error text.
#   2. No `mail`, certificate missing: status 1 (as before), the same plain line, no error text.
#   3. `mail` present, two alert emails: the alert goes to both, on success and on failure, and no "not installed" line.
#   4. A second run of the patch on a job the patch made keeps the same domain and the same two emails.
# The test runs the real patch text on a scratch folder with fake systemctl, openssl and keytool. No root, no network.
# It needs GNU sed, grep -P and mv (Linux; on a Mac run it in a Linux container):
#   bash .github/ci/test_renewal_job_no_mail.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
PATCH=patches/fix-caddy-renewal.sh
REPO=$(pwd)
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

if ! echo 'for email in a@b; do' | grep -oP '(?<=for email in ).*?(?=;)' > /dev/null 2>&1 || ! mv --version 2>/dev/null | grep -q GNU; then
    echo "skip: this box has no GNU grep -P or GNU mv (the CI runner and the Linux boxes have them)"
    exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ---- the PATH of a box with no `mail`: the fakes and the real tools the scripts use, and nothing else -------------
nomail="$work/nomail"; mkdir -p "$nomail"
cat > "$nomail/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$FAKE_LOG"
exit 0
EOF
cat > "$nomail/openssl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do [ "$1" = "-out" ] && { echo p12 > "$2"; break; }; shift; done
exit 0
EOF
cat > "$nomail/keytool" <<'EOF'
#!/bin/sh
case "$*" in
  *-importkeystore*) prev=""; for a in "$@"; do [ "$prev" = "-destkeystore" ] && echo NEWJKS > "$a"; prev="$a"; done ;;
  *-list*) f=""; prev=""; for a in "$@"; do [ "$prev" = "-keystore" ] && f="$a"; prev="$a"; done; grep -q NEWJKS "$f" 2> /dev/null; exit $? ;;
esac
exit 0
EOF
# The job hands the last write of the keystore to the keystore's account. This test does not run as root: run it as us.
cat > "$nomail/runuser" <<'EOF'
#!/bin/sh
[ "$1" = "-u" ] || exit 64
shift 2
[ "$1" = "--" ] && shift
exec "$@"
EOF
chmod +x "$nomail"/*
for t in bash sh env grep head cut cp install mkdir date cat sed rm mv tee mktemp setsid dirname touch id chmod; do
    p=$(command -v "$t") && [ -x "$p" ] && ln -sf "$p" "$nomail/$t"
done
# The same box with a `mail` command: it records its arguments and reads the body.
withmail="$work/withmail"; mkdir -p "$withmail"
cat > "$withmail/mail" <<'EOF'
#!/bin/sh
cat > /dev/null; echo "mail $*" >> "$FAKE_LOG"
EOF
chmod +x "$withmail/mail"
if PATH="$nomail" command -v mail > /dev/null 2>&1; then echo "test setup: the no-mail PATH still finds mail"; exit 2; fi

# ---- a scratch root R that stands in for / ----------------------------------------------------------------------
CERT_REL="var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/tak.example.com"
NEW_REL=usr/local/sbin/takserver-renew-letsencrypt.sh
OLD_REL=opt/tak/renew-letsencrypt.sh
UNIT_REL=etc/systemd/system/takserver-cert-renewal.service
JKS_REL=opt/tak/certs/files/takserver-le.jks
EMAILS="ops@example.com second@example.org"
new_root() {  # an install from before, with two alert emails in its job
    R=$(mktemp -d "$work/root.XXXXXX")
    mkdir -p "$R/opt/tak/certs/files" "$R/var/log" "$R/etc/systemd/system" "$R/$CERT_REL"
    echo crt > "$R/$CERT_REL/tak.example.com.crt"; echo key > "$R/$CERT_REL/tak.example.com.key"
    printf '#!/bin/bash\nTAK_DOMAIN="tak.example.com"\nfor email in %s; do :; done\n' "$EMAILS" > "$R/$OLD_REL"
    printf '[Unit]\nDescription=x\n\n[Service]\nType=oneshot\nExecStart=%s\n' "$R/$OLD_REL" > "$R/$UNIT_REL"
    export FAKE_LOG="$R/calls"; : > "$FAKE_LOG"
}
sandbox() {  # SRC DEST: prefix every absolute path with R, and let the script run without being root
    sed -e 's|"\$EUID" -ne 0|0 -ne 0|' \
        -e "s|/opt/tak|$R/opt/tak|g" -e "s|/var/lib/caddy|$R/var/lib/caddy|g" -e "s|/etc/systemd/system|$R/etc/systemd/system|g" \
        -e "s|/var/log/takserver|$R/var/log/takserver|g" -e "s|/usr/local/sbin|$R/usr/local/sbin|g" -e "s|/var/backups|$R/var/backups|g" "$1" > "$2"
}
run_patch() { sandbox "$REPO/$PATCH" "$R/patch.sh"; PATH="$nomail" "$BASH" "$R/patch.sh" > "$R/patch.out" 2>&1; }
# run_job MAIL: the job as the timer runs it. MAIL is "mail" or "nomail".
run_job() {
    local p="$nomail"; [ "$1" = "mail" ] && p="$withmail:$nomail"
    : > "$FAKE_LOG"; : > "$R/var/log/takserver-cert-renewal.log"
    PATH="$p" TAK_OWNER="$(id -un):$(id -gn)" "$BASH" "$R/$NEW_REL" > "$R/job.out" 2>&1; rc=$?
}
old_keystore() { echo OLDJKS > "$R/$JKS_REL"; touch -d '2000-01-01' "$R/$JKS_REL"; }   # older than the certificate
plain_line() { grep -qF 'No alert email sent: the mail command is not installed on this box.' "$R/var/log/takserver-cert-renewal.log"; }
no_error_text() { ! grep -qi 'command not found' "$R/job.out"; }   # not "not found": the job's own error line says "files not found"
mails() { grep -c "^mail -s $1 " "$FAKE_LOG"; }

new_root; run_patch
if [ ! -f "$R/$NEW_REL" ] || ! bash -n "$R/$NEW_REL"; then
    fail "the patch did not write a renewal job that parses" "$(tail -n 5 "$R/patch.out")"
    echo "$fails check(s) failed"; exit 1
fi
ok "the patch writes a renewal job that parses"

# 1. no mail, good run
old_keystore; run_job nomail
if [ "$rc" -eq 0 ] && grep -q NEWJKS "$R/$JKS_REL" && grep -q '^restart takserver$' "$FAKE_LOG" && plain_line && no_error_text; then
    ok "no mail command, good run: status 0, keystore rebuilt, TAK Server restarted, one plain line in the log, no error text"
else fail "no mail command, good run (status $rc, keystore: $(cat "$R/$JKS_REL"), plain line: $(plain_line && echo yes || echo NO))" "$(tail -n 4 "$R/job.out")"; fi

# 2. no mail, certificate missing
rm -f "$R/$CERT_REL/tak.example.com.crt"; old_keystore; run_job nomail
if [ "$rc" -eq 1 ] && [ "$(cat "$R/$JKS_REL")" = "OLDJKS" ] && plain_line && no_error_text; then
    ok "no mail command, certificate missing: status 1 as before, old keystore kept, one plain line in the log, no error text"
else fail "no mail command, certificate missing (status $rc)" "$(tail -n 4 "$R/job.out")"; fi
echo crt > "$R/$CERT_REL/tak.example.com.crt"

# 3. mail present, two emails: the alerts still go out, on success and on failure
old_keystore; run_job mail
if [ "$rc" -eq 0 ] && [ "$(mails 'TAK Server Certificate Renewed')" = 2 ] && grep -q ' ops@example.com$' "$FAKE_LOG" \
    && grep -q ' second@example.org$' "$FAKE_LOG" && ! plain_line; then
    ok "mail present, good run: the renewed alert goes to both emails, no 'not installed' line"
else fail "mail present, good run (status $rc, renewed alerts: $(mails 'TAK Server Certificate Renewed'))" "$(cat "$FAKE_LOG")"; fi
rm -f "$R/$CERT_REL/tak.example.com.crt"; old_keystore; run_job mail
if [ "$rc" -eq 1 ] && [ "$(mails 'TAK Certificate Renewal FAILED')" = 2 ] && ! plain_line; then
    ok "mail present, certificate missing: the failed alert goes to both emails, status 1"
else fail "mail present, certificate missing (status $rc, failed alerts: $(mails 'TAK Certificate Renewal FAILED'))" "$(cat "$FAKE_LOG")"; fi
echo crt > "$R/$CERT_REL/tak.example.com.crt"

# 4. a second run of the patch reads the domain and the emails from the job the patch made
cp "$R/$NEW_REL" "$R/job-first.sh"
run_patch; rc=$?
if [ "$rc" -eq 0 ] && grep -q '^TAK_DOMAIN="tak.example.com"$' "$R/$NEW_REL" \
    && [ "$(grep -c "^ *for email in $EMAILS; do\$" "$R/$NEW_REL")" = 2 ] && bash -n "$R/$NEW_REL"; then
    ok "a second run of the patch keeps the domain and both emails"
else fail "a second run of the patch (status $rc)" "$(grep -n 'TAK_DOMAIN=\|for email in' "$R/$NEW_REL")" "$(tail -n 3 "$R/patch.out")"; fi

if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
