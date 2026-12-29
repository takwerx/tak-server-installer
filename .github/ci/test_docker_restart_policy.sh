#!/usr/bin/env bash
# Checks that docker/tak-docker-install.sh starts every container with a restart policy (ops #2549).
#
# Field, Dec 2026 (v1.0.6 T&E): the install started both containers with a plain "docker run -d" and no restart policy, so after a
# reboot or a Docker restart TAK Server stayed down until someone ran docker start by hand. Every container the installer starts
# must carry --restart "$RESTART_POLICY", and the default must be unless-stopped: that policy brings the containers back after a
# reboot, but leaves them down after a clean stop with tak-docker-stop.sh (ops #762). The check reads the script, so no Docker,
# no root and no network are needed:
#   bash .github/ci/test_docker_restart_policy.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
INSTALL=docker/tak-docker-install.sh
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

[ -f "$INSTALL" ] || { echo "$INSTALL does not exist"; exit 2; }

# --- the default policy
if grep -qE '^RESTART_POLICY="unless-stopped"$' "$INSTALL"; then
  ok "RESTART_POLICY defaults to unless-stopped (back after a reboot, still down after tak-docker-stop.sh)"
else
  fail "RESTART_POLICY=\"unless-stopped\" is not set at the start of a line in $INSTALL"
fi

# --- every "docker run -d" statement, with its continuation lines joined into one line
runs=$(sed -e ':a' -e '/\\$/{N;s/\\\n/ /;ta' -e '}' "$INSTALL" | grep -E '\$DOCKER run -d( |$)')
n=$(printf '%s\n' "$runs" | grep -c . || true)
if [ "$n" -ge 3 ]; then ok "found $n docker run -d statements (database with data, database without data, TAK Server)"; else fail "expected at least 3 docker run -d statements, found $n"; fi

bad=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  case "$line" in
    *'--restart "$RESTART_POLICY"'*) ;;
    *) bad=$((bad + 1)); fail "a docker run -d has no --restart \"\$RESTART_POLICY\": the container stays down after a reboot" "$(printf '%s' "$line" | cut -c1-160)" ;;
  esac
done <<< "$runs"
[ "$bad" -eq 0 ] && [ "$n" -ge 3 ] && ok "every docker run -d carries --restart \"\$RESTART_POLICY\""

[ "$fails" -eq 0 ] && echo "all docker restart-policy checks passed" || echo "$fails docker restart-policy check(s) failed"
[ "$fails" -eq 0 ]
