#!/usr/bin/env bash
# Checks that Compose gives TAK Server's health check the admin certificate name and password (ops #3050):
# the hardened image signs in to 8443 with them, so without them the container never gets healthy.
#   bash .github/ci/test_docker_compose_health.sh   (needs docker compose and python3; no Docker daemon)
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
INSTALL=docker/tak-docker-install.sh
COMPOSE=docker/docker-compose.yml
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

if ! docker compose version >/dev/null 2>&1; then
  if [ -n "${CI:-}" ]; then echo "FAIL docker compose is missing"; exit 1; fi
  echo "skip docker compose is not installed here"; exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$COMPOSE" "$work/docker-compose.yml"

# resolved NAME [VAR=value ...]: the value the takserver service gets, as Compose resolves it
resolved() {
  local name="$1"; shift
  (cd "$work" && env -u ADMIN_CERT_NAME -u ADMIN_CERT_PASS VERSION=test "$@" docker compose config --format json) \
    | python3 -I -c 'import json, sys
env = json.load(sys.stdin)["services"]["takserver"].get("environment", {})
print((env.get(sys.argv[1]) or "").replace("$$", "$"))' "$name"
}

expect() {  # label, expected, NAME [VAR=value ...]
  local label="$1" want="$2" got; shift 2
  got=$(resolved "$@")
  if [ "$got" = "$want" ]; then ok "$label"; else fail "$label: $1 is '$got', expected '$want'"; fi
}

# The install script creates the admin certificate, so its values are the defaults.
cert=$(sed -nE 's/^ADMIN_CERT="([^"]*)".*/\1/p' "$INSTALL")
pass=$(sed -nE 's/^CERT_PASS="([^"]*)".*/\1/p' "$INSTALL")
if [ -n "$cert" ] && [ -n "$pass" ]; then ok "install script: certificate name and password found"; \
else fail "install script: ADMIN_CERT or CERT_PASS not found"; fi

expect "default: certificate name is the install script's" "$cert" ADMIN_CERT_NAME
expect "default: certificate password is the install script's" "$pass" ADMIN_CERT_PASS
expect "shell: certificate name can be changed" ops ADMIN_CERT_NAME ADMIN_CERT_NAME=ops
expect "shell: certificate password can be changed" 'Xy 1:z' ADMIN_CERT_PASS 'ADMIN_CERT_PASS=Xy 1:z'

# shellcheck disable=SC2016  # the $ is a literal part of the test password
printf '%s\n' "ADMIN_CERT_NAME='webadmin'" "ADMIN_CERT_PASS='a\$b c#d'" > "$work/.env"
expect ".env: certificate name can be changed" webadmin ADMIN_CERT_NAME
# shellcheck disable=SC2016
expect ".env: a password with \$, space and # arrives unchanged" 'a$b c#d' ADMIN_CERT_PASS

[ "$fails" -eq 0 ] && echo "all docker compose health checks passed" || echo "$fails docker compose health check(s) failed"
[ "$fails" -eq 0 ]
