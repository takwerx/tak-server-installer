#!/usr/bin/env bash
# Checks the low-risk hardening of the Ubuntu Hardening script and the Docker install (ops #2487).
#   1. The health endpoint listens on 127.0.0.1 by default, runs as `nobody`, and ufw opens 8080 only after a yes.
#   2. The cert watch job uses a private temp file (no fixed /tmp name).
#   3. sasl_passwd is created with umask 077; the Gmail password is read with `read -s`; no-TLS mail needs a typed YES.
#   4. logrotate for the guard dog logs has a `su` line.
#   5. The Docker install does not write the database password to its log, and finds the real user with SUDO_UID.
#   6. No doc or patch tells the user to pipe curl into a root shell.
# No root, no network:
#   bash .github/ci/test_hardening_file_modes.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

H=ubuntu-22.04/Ubuntu_22.04_TAK_Server_Hardening.sh
D=docker/tak-docker-install.sh
[ -f "$H" ] && [ -f "$D" ] || { echo "FAIL missing $H or $D"; exit 2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# --- 1a. the health question: default closed, only yes opens it
# >>> health-public-block
block=$(sed -n '/^# BEGIN health_public$/,/^# END health_public$/p' "$H")
if [ -z "$block" ]; then
  fail "health endpoint: no '# BEGIN health_public' block in $H (the 0.0.0.0 default is still there)"
else
  for case_in in "" "n" "no" "garbage"; do
    got=$(TAK_HEALTH_PUBLIC="${case_in:-x}" bash -c "$block"$'\n''echo "$HEALTH_PUBLIC $HEALTH_BIND"' </dev/null 2>/dev/null | tail -1)
    [ "$got" = "no 127.0.0.1" ] && ok "TAK_HEALTH_PUBLIC='${case_in:-x}' keeps the health check on 127.0.0.1" \
      || fail "TAK_HEALTH_PUBLIC='${case_in:-x}' gave '$got', expected 'no 127.0.0.1'"
  done
  # no answer at all (no terminal, closed stdin) must also stay closed
  got=$(env -u TAK_HEALTH_PUBLIC bash -c "$block"$'\n''echo "$HEALTH_PUBLIC $HEALTH_BIND"' </dev/null 2>/dev/null | tail -1)
  [ "$got" = "no 127.0.0.1" ] && ok "no answer keeps the health check on 127.0.0.1" \
    || fail "no answer gave '$got', expected 'no 127.0.0.1'"
  for yes_in in y yes YES; do
    got=$(TAK_HEALTH_PUBLIC="$yes_in" bash -c "$block"$'\n''echo "$HEALTH_PUBLIC $HEALTH_BIND"' </dev/null 2>/dev/null | tail -1)
    [ "$got" = "yes 0.0.0.0" ] && ok "TAK_HEALTH_PUBLIC=$yes_in opens the health check to 0.0.0.0" \
      || fail "TAK_HEALTH_PUBLIC=$yes_in gave '$got', expected 'yes 0.0.0.0'"
  done
fi
# <<< health-public-block

# --- 1b. the python endpoint reads the bind address from the environment, never a fixed 0.0.0.0
if grep -nE "HTTPServer\(\('0\.0\.0\.0'" "$H" >/dev/null; then
  fail "health endpoint binds a fixed 0.0.0.0" "$(grep -nE "HTTPServer\(\('0\.0\.0\.0'" "$H")"
elif grep -q "TAK_HEALTH_BIND', '127.0.0.1'" "$H"; then ok "health endpoint reads TAK_HEALTH_BIND, default 127.0.0.1"
else fail "health endpoint does not read TAK_HEALTH_BIND with a 127.0.0.1 default"; fi

# --- 1c. the unit runs without privileges
unit=$(sed -n '/^cat > \/etc\/systemd\/system\/tak-health.service/,/^EOF$/p' "$H")
for want in 'User=nobody' 'NoNewPrivileges=yes' 'PrivateTmp=yes' 'ProtectSystem=strict' 'ProtectHome=yes' 'Environment=TAK_HEALTH_BIND='; do
  if printf '%s\n' "$unit" | grep -qF "$want"; then ok "tak-health.service has $want"
  else fail "tak-health.service is missing $want"; fi
done

# --- 1d. ufw opens 8080 only inside the yes branch
if grep -nE '^[[:space:]]*ufw allow 8080/tcp' "$H" >/dev/null; then
  ln=$(grep -nE '^[[:space:]]*ufw allow 8080/tcp' "$H" | head -1 | cut -d: -f1)
  prev=$(sed -n "$((ln - 3)),$((ln - 1))p" "$H")
  if printf '%s\n' "$prev" | grep -q 'HEALTH_PUBLIC" = "yes"'; then ok "ufw allow 8080/tcp is inside the yes branch"
  else fail "ufw allow 8080/tcp is not guarded by the health question (line $ln)"; fi
  [ "$(grep -cE '^[[:space:]]*ufw allow 8080/tcp' "$H")" = 1 ] && ok "ufw allow 8080/tcp appears once" \
    || fail "ufw allow 8080/tcp appears more than once"
else
  fail "no 'ufw allow 8080/tcp' found (the yes branch must open the port)"
fi

# --- 2. cert watch: a private temp file
if grep -q '/tmp/takserver-le-temp.pem' "$H"; then
  fail "the cert watch job still uses the fixed /tmp/takserver-le-temp.pem" "$(grep -n '/tmp/takserver-le-temp.pem' "$H")"
else ok "no fixed /tmp/takserver-le-temp.pem"; fi
if grep -qE 'TEMP_CERT=\$\(mktemp ' "$H" && grep -qE "trap 'rm -f \"\\\$TEMP_CERT\"' EXIT" "$H"; then
  ok "cert watch uses mktemp and removes the file with a trap"
else fail "cert watch does not use mktemp plus a trap"; fi

# --- 3. mail secrets
if grep -E 'sasl_passwd( |$)' "$H" | grep -E '>[[:space:]]*/etc/postfix/sasl_passwd' | grep -qv 'umask 077'; then
  fail "sasl_passwd is written without umask 077" "$(grep -n '> /etc/postfix/sasl_passwd' "$H")"
else
  grep -qE 'umask 077; echo .*> /etc/postfix/sasl_passwd' "$H" && ok "sasl_passwd is written under umask 077" \
    || fail "did not find the sasl_passwd write under umask 077"
fi
if grep -nE 'read .*GMAIL_APP_PASSWORD' "$H" | grep -qv -- ' -s '; then
  fail "the Gmail app password is read with echo on" "$(grep -n 'read .*GMAIL_APP_PASSWORD' "$H")"
else ok "the Gmail app password is read with read -s"; fi
if grep -q 'Type YES to continue with no encryption' "$H"; then ok "no-TLS mail needs a typed YES"
else fail "no-TLS mail option has no typed YES gate"; fi

# --- 4. logrotate su line for the TAK Server logs (the folder is owned by tak, so logrotate needs `su`)
if sed -n '/^\/opt\/tak\/logs\/\*\.log {/,/^}/p' "$H" | grep -qE '^[[:space:]]*su tak tak$'; then
  ok "logrotate for /opt/tak/logs has 'su tak tak'"
else fail "logrotate for /opt/tak/logs has no 'su tak tak' line"; fi

# --- 5. Docker install: password not in the log; real user found with SUDO_UID
if grep -nE 'log .*\$\{?DB_PASS' "$D" >/dev/null; then
  fail "the Docker install writes the database password to its log" "$(grep -nE 'log .*\$\{?DB_PASS' "$D")"
else ok "the Docker install does not log the database password"; fi
if grep -q 'SUDO_UID' "$D"; then ok "the Docker install uses SUDO_UID for the certs folder owner"
else fail "the Docker install does not use SUDO_UID (certs/files is owned by uid 1000 when run as root)"; fi

# --- 6. no curl | bash as root in docs and patches
hits=$(git grep -nE 'curl[^|]*\|[[:space:]]*(sudo )?(ba)?sh' -- patches docs README.md DEPLOYMENT-GUIDE.md QUICK-START.md 2>/dev/null)
if [ -z "$hits" ]; then ok "no 'curl | bash' in docs or patches"
else fail "docs or patches pipe curl into a shell" "$hits"; fi

if [ "$fails" -eq 0 ]; then echo "all hardening checks passed"; exit 0; fi
echo "$fails hardening check(s) failed"; exit 1
