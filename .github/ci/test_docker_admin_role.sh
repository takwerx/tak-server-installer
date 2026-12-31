#!/usr/bin/env bash
# Step 12 of docker/tak-docker-install.sh must give the admin certificate the administrator role, or say it did not (ops #3085).
#
# Field, Dec 31, 2026 (Ubuntu 22.04 ARM64, TAK Server 5.9): `certmod -A` failed because TAK Server was not ready 45 s after its start.
# The script sent the error to /dev/null, warned "may already exist" and printed "Admin certificate authorized". UserAuthenticationFile.xml
# had no ROLE_ADMIN, so the admin certificate got HTTP 403 on 8443 while clients and enrollment still worked.
# The check cuts the promote_admin block out of the script and runs it against a fake `docker`, so no Docker, no root and no network
# are needed. The fake `certmod` fails a set number of times, then writes ROLE_ADMIN into a stand-in UserAuthenticationFile.xml:
#   bash .github/ci/test_docker_admin_role.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
INSTALL=docker/tak-docker-install.sh
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# --- the block exists
sed -n '/^# BEGIN promote_admin$/,/^# END promote_admin$/p' "$INSTALL" > "$work/block.sh"
if [ -s "$work/block.sh" ]; then ok "$INSTALL has the promote_admin block"; else fail "$INSTALL has no promote_admin block"; echo "$fails check(s) failed"; exit 1; fi

# --- the script itself: no thrown-away error, "authorized" only after the check, a failed role fails the install
if sed -n '/^# 12\. Create Admin User/,/^# 13\./p' "$INSTALL" | grep -q '2>/dev/null'; then
    fail "step 12 still sends an error to /dev/null"
else
    ok "step 12 does not send an error to /dev/null"
fi
line=$(grep -n '^    log "Admin certificate authorized' "$INSTALL" | head -1 | cut -d: -f1)
if [ -n "$line" ] && sed -n "$((line - 2)),${line}p" "$INSTALL" | grep -q 'ADMIN_PROMOTED=true'; then
    ok "\"Admin certificate authorized\" is printed only in the success branch"
else
    fail "\"Admin certificate authorized\" is missing or not inside the success branch (line ${line:-none})"
fi
if grep -q '^\[ "\$ADMIN_PROMOTED" = true \] || exit 1$' "$INSTALL"; then ok "the install exits 1 when the admin role was not set"; else fail "the install does not exit 1 when the admin role was not set"; fi
if grep -q 'ADMIN_PROMOTED" = true \]; then' "$INSTALL" && grep -q 'has NO administrator role' "$INSTALL"; then
    ok "the summary banner changes when the admin role was not set"
else
    fail "the summary still says Complete when the admin role was not set"
fi

# --- fake docker. FAKE_STATE is a folder: calls (certmod count), role (exists when ROLE_ADMIN is in the file).
cat > "$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
# usage: docker exec CONTAINER bash -c "CMD"
[ "$1" = exec ] || exit 0
cmd="${@: -1}"
case "$cmd" in
  *"certmod -A"*)
      n=$(( $(cat "$FAKE_STATE/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_STATE/calls"
      if [ "$n" -le "${FAKE_CERTMOD_FAILS:-0}" ]; then
          echo "Exception: IgniteClientDisconnectedException: Client node disconnected (call $n)"
          exit 1
      fi
      [ -n "${FAKE_NO_WRITE:-}" ] || touch "$FAKE_STATE/role"
      [ -z "${FAKE_ALREADY:-}" ] || exit 1
      echo "New User Added: admin ROLE_ADMIN"; exit 0 ;;
  *"UserAuthenticationFile.xml"*) [ -e "$FAKE_STATE/role" ] ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$work/bin/docker"

# run <name> [VAR=value ...]: runs promote_admin with a fresh state; sets rc, calls, output
run() {
    local name="$1"; shift
    rm -rf "$work/state"; mkdir "$work/state"
    out=$(env PATH="$work/bin:$PATH" FAKE_STATE="$work/state" TAK_ADMIN_TRIES=5 TAK_ADMIN_WAIT=0 "$@" bash -c '
        DOCKER=docker
        warn() { echo "[!] $1"; }; err() { echo "[ERROR] $1" >&2; }
        source "$0"
        promote_admin takserver admin' "$work/block.sh" 2>&1)
    rc=$?
    calls=$(cat "$work/state/calls" 2>/dev/null || echo 0)
    echo "     ($name: exit $rc, certmod called $calls time(s))"
}

# 1. works at once
run "works at once"
{ [ "$rc" -eq 0 ] && [ "$calls" -eq 1 ]; } && ok "certmod works the first time: success after 1 call" || fail "certmod works the first time" "exit $rc, $calls calls" "$out"

# 2. TAK Server not ready: fails twice, then works. This is the field failure.
run "ready on the 3rd try" FAKE_CERTMOD_FAILS=2
{ [ "$rc" -eq 0 ] && [ "$calls" -eq 3 ]; } && ok "certmod fails twice, then works: retried, success after 3 calls" || fail "certmod fails twice, then works" "exit $rc, $calls calls" "$out"
echo "$out" | grep -q "try 1 of 5" && ok "each retry says why it waits" || fail "a retry did not say why it waits" "$out"

# 3. never works: must fail, with the error text shown (not thrown away)
run "never works" FAKE_CERTMOD_FAILS=999
{ [ "$rc" -ne 0 ] && [ "$calls" -eq 5 ]; } && ok "certmod never works: returns 1 after 5 tries" || fail "certmod never works" "exit $rc, $calls calls" "$out"
echo "$out" | grep -q "IgniteClientDisconnectedException" && ok "the certmod error text is shown" || fail "the certmod error text is not shown" "$out"
echo "$out" | grep -qi "authorized" && fail "a failed role still says authorized" "$out" || ok "a failed role never says authorized"

# 4. certmod exits 0 but the file has no ROLE_ADMIN: not a pass
run "exit 0, no role in the file" FAKE_NO_WRITE=1
{ [ "$rc" -ne 0 ] && [ "$calls" -eq 5 ]; } && ok "certmod exits 0 but the role is missing: still a failure" || fail "certmod exit 0 with no role counted as a pass" "exit $rc, $calls calls" "$out"

# 5. already promoted: certmod answers non-zero, the file has the role
run "already promoted" FAKE_ALREADY=1
{ [ "$rc" -eq 0 ] && [ "$calls" -eq 1 ]; } && ok "already promoted (certmod non-zero, role in the file): success" || fail "already promoted counted as a failure" "exit $rc, $calls calls" "$out"

# --- shellcheck on the block, when shellcheck is there (the static job runs it on the whole script)
if command -v shellcheck > /dev/null; then
    { echo '#!/usr/bin/env bash'; echo 'DOCKER=docker; warn() { :; }; err() { :; }'; cat "$work/block.sh"; } > "$work/sc.sh"
    shellcheck "$work/sc.sh" && ok "shellcheck is clean on the block" || fail "shellcheck found problems in the block"
fi

echo
if [ "$fails" -eq 0 ]; then echo "all checks passed"; else echo "$fails check(s) failed"; exit 1; fi
