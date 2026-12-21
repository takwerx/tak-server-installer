#!/usr/bin/env bash
# Checks that the Docker install publishes only the ports it needs, and that the firewall helper
# lets only those through (ops #624). No Docker, no root, no network:
#   bash .github/ci/test_docker_ports.sh   (needs python3 with PyYAML)
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
INSTALL=docker/tak-docker-install.sh
COMPOSE=docker/docker-compose.yml
FW=docker/tak-docker-firewall.sh
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

# --- compose file: every port except the three client ports binds to loopback unless TAK_FED_BIND says otherwise
bad=$(python3 -I - "$COMPOSE" <<'PY'
import re, sys, yaml
allowed = {"8089", "8443", "8446"}
doc = yaml.safe_load(open(sys.argv[1]))
for name, svc in doc["services"].items():
    for p in svc.get("ports", []):
        # Resolve ${VAR:-default} the way compose does when VAR is unset.
        spec = re.sub(r"\$\{[A-Za-z_]+:-([^}]*)\}", r"\1", str(p))
        parts = spec.split(":")
        host_port = parts[-2]
        bind = parts[0] if len(parts) == 3 else ""
        if name == "takserver-db" or host_port not in allowed:
            if bind != "127.0.0.1":
                print(f"{name}: {p} publishes on every interface by default")
PY
)
rc=$?
if [ "$rc" -ne 0 ]; then fail "compose file could not be read"; \
elif [ -n "$bad" ]; then fail "compose publishes optional ports on every interface" "$bad"; \
else ok "compose: only 8089, 8443, 8446 are open by default"; fi

# --- install script: the same, for the docker run lines
unsafe_specs() {
  local spec
  while read -r spec; do
    case "$spec" in
      8089:8089|8443:8443|8446:8446|127.0.0.1:*|\$\{FED_BIND\}:*|\$DB_PORT) ;;
      *) echo "$spec" ;;
    esac
  done < <(grep -E '^[[:space:]]+-p ' "$INSTALL" | grep -oE -- '-p +"?[^ "]+"?' | sed -E 's/^-p +"?//; s/"?$//')
}
bad=$(unsafe_specs)
if [ -n "$bad" ]; then fail "install script publishes a port on every interface" "$bad"; \
else ok "install script: only 8089, 8443, 8446 are published on every interface"; fi

if grep -qE '^FEDERATION_PORTS=false( |$)' "$INSTALL"; then ok "install script: federation ports are off by default"; \
else fail "install script: FEDERATION_PORTS must default to false"; fi
if grep -qE '^    FED_BIND="127\.0\.0\.1"$' "$INSTALL"; then ok "install script: federation ports bind to loopback when off"; \
else fail "install script: FED_BIND must be 127.0.0.1 when federation is off"; fi

# --- install script: finds the firewall helper however it is started (ops #641: run as ./docker/tak-docker-install.sh,
# the script had already changed folder when it looked, so the helper was never found and the rules were never installed)
dir_line=$(grep -m1 -E '^SCRIPT_DIR=' "$INSTALL")
first_cd=$(grep -n -m1 -E '^[[:space:]]*cd ' "$INSTALL" | cut -d: -f1)
dir_at=$(grep -n -m1 -E '^SCRIPT_DIR=' "$INSTALL" | cut -d: -f1)
if [ -n "$dir_line" ] && [ "${dir_at:-999999}" -lt "${first_cd:-0}" ]; then ok "install script: finds its own folder before the first cd"; \
else fail "install script: SCRIPT_DIR must be set before the script changes folder"; fi
if grep -qE '^FW_SCRIPT="\$\{SCRIPT_DIR\}/tak-docker-firewall\.sh"$' "$INSTALL"; then ok "install script: looks for the firewall helper beside itself"; \
else fail "install script: FW_SCRIPT must be \${SCRIPT_DIR}/tak-docker-firewall.sh"; fi
work=$(mktemp -d)
printf '#!/bin/bash\n%s\ncd /\necho "$SCRIPT_DIR"\n' "$dir_line" > "$work/probe.sh"
found=$(cd "$work" && bash ./probe.sh 2>&1)
if [ "$found" = "$work" ] || [ "$found" = "$(cd "$work" && pwd -P)" ]; then ok "install script: the SCRIPT_DIR line gives the right folder for a relative start"; \
else fail "install script: SCRIPT_DIR is '$found' when started as ./probe.sh in $work"; fi
rm -rf "$work"

# --- firewall helper: dry run
out=$(bash "$FW" print 8089 8443 8446 2>&1); rc=$?
# `print` shows the IPv4 commands and then the same set for ip6tables (ops #2493); the checks below read each family on its own.
out6=$(printf '%s\n' "$out" | grep '^ip6tables ')
out=$(printf '%s\n' "$out" | grep '^iptables ')
allowed=$(printf '%s\n' "$out" | sed -nE 's/.*--ctorigdstport ([0-9]+) -j RETURN$/\1/p' | tr '\n' ' ')
if [ "$rc" -eq 0 ] && [ "$allowed" = "8089 8443 8446 " ]; then ok "firewall: allows exactly the three ports"; \
else fail "firewall: allowed ports are '$allowed' (exit $rc)" "$out"; fi
if printf '%s\n' "$out" | grep -qE -- '-A TAK-DOCKER-FW -j DROP$'; then ok "firewall: drops every other port"; \
else fail "firewall: no final DROP" "$out"; fi
if printf '%s\n' "$out" | grep -qE -- '-I DOCKER-USER 1 .*--ctstate DNAT.*-j TAK-DOCKER-FW$'; then ok "firewall: hooked first in DOCKER-USER"; \
else fail "firewall: not hooked into DOCKER-USER" "$out"; fi
if [ "$(printf '%s\n' "$out" | grep -cE -- '-A TAK-DOCKER-FW -i (lo|docker0|br-\+) -j RETURN$')" -eq 3 ]; then ok "firewall: leaves loopback and Docker bridges alone"; \
else fail "firewall: loopback and bridges must be excluded" "$out"; fi

out=$(bash "$FW" print 8089 8444 9000 9001 2>&1 | grep '^iptables ')
allowed=$(printf '%s\n' "$out" | sed -nE 's/.*--ctorigdstport ([0-9]+) -j RETURN$/\1/p' | tr '\n' ' ')
if [ "$allowed" = "8089 8444 9000 9001 " ]; then ok "firewall: opens federation ports when asked"; \
else fail "firewall: allowed ports are '$allowed'"; fi

for badport in abc 0 70000 "80;ls"; do
  if bash "$FW" print "$badport" >/dev/null 2>&1; then fail "firewall: accepted bad port '$badport'"; else ok "firewall: refuses bad port '$badport'"; fi
done

# --- IPv6 and the check report (ops #2493). The firewall script runs against stub iptables, ip6tables, ss and ufw
# programs that answer from fixture files, so no root and no Docker are needed.
v6allowed=$(printf '%s\n' "$out6" | sed -nE 's/.*--ctorigdstport ([0-9]+) -j RETURN$/\1/p' | tr '\n' ' ')
if [ "$v6allowed" = "8089 8443 8446 " ] && printf '%s\n' "$out6" | grep -qE -- '^ip6tables -I DOCKER-USER 1 .*--ctstate DNAT.*-j TAK-DOCKER-FW$' \
   && printf '%s\n' "$out6" | grep -qE -- '^ip6tables -A TAK-DOCKER-FW -j DROP$'; then ok "firewall: print gives the same rule set for ip6tables"; \
else fail "firewall: print has no complete ip6tables rule set (allowed '$v6allowed')" "$out6"; fi

stubs=$(mktemp -d)
mkdir -p "$stubs/bin"
cat > "$stubs/bin/iptables" <<'STUB'
#!/bin/bash
tool=$(basename "$0")
fx="$STUB_DIR/$tool"
echo "$tool $*" >> "$STUB_DIR/log"
args=" $* "
case "$args" in
  *" -n -L DOCKER-USER "*) [ -f "$fx.hook" ] || exit 1 ;;
  *" -n -L TAK-DOCKER-FW "*) [ -f "$fx.chain" ] || exit 1 ;;
  *" -N TAK-DOCKER-FW "*) [ -f "$fx.chain" ] && exit 1; touch "$fx.chain" ;;
  *" -X TAK-DOCKER-FW "*) rm -f "$fx.chain" ;;
  *" -D DOCKER-USER "*) exit 1 ;;   # nothing left to unhook, so the unhook loop ends
  *" -A TAK-DOCKER-FW "*--ctorigdstport*) [ "$tool" = ip6tables ] && [ -f "$STUB_DIR/fail-v6" ] && exit 1; exit 0 ;;
  *" -S DOCKER-USER "*) cat "$fx.docker-user" ;;
  *" -S TAK-DOCKER-FW "*) cat "$fx.fw" ;;
  *" -t nat -S DOCKER "*) cat "$fx.nat" ;;
esac
exit 0
STUB
cp "$stubs/bin/iptables" "$stubs/bin/ip6tables"
cat > "$stubs/bin/ss" <<'STUB'
#!/bin/bash
cat "$STUB_DIR/ss"
STUB
cat > "$stubs/bin/ufw" <<'STUB'
#!/bin/bash
[ -f "$STUB_DIR/ufw-active" ] && echo "Status: active" || echo "Status: inactive"
STUB
chmod +x "$stubs/bin/"*

# fixtures: a healthy Docker TAK Server box. 5432 is published on loopback only.
fx_reset() {
  rm -f "$stubs"/iptables.* "$stubs"/ip6tables.* "$stubs/ufw-active" "$stubs/fail-v6" "$stubs/log"
  : > "$stubs/log"
  touch "$stubs/iptables.hook" "$stubs/iptables.chain"
  printf '%s\n' '-N DOCKER-USER' '-A DOCKER-USER -m conntrack --ctstate DNAT -j TAK-DOCKER-FW' '-A DOCKER-USER -j RETURN' > "$stubs/iptables.docker-user"
  printf '%s\n' '-N TAK-DOCKER-FW' '-A TAK-DOCKER-FW -i lo -j RETURN' \
    '-A TAK-DOCKER-FW -m conntrack --ctorigdstport 8089 -j RETURN' \
    '-A TAK-DOCKER-FW -m conntrack --ctorigdstport 8443 -j RETURN' \
    '-A TAK-DOCKER-FW -m conntrack --ctorigdstport 8446 -j RETURN' '-A TAK-DOCKER-FW -j DROP' > "$stubs/iptables.fw"
  printf '%s\n' '-N DOCKER' \
    '-A DOCKER ! -i br-aaa -p tcp -m tcp --dport 8089 -j DNAT --to-destination 172.18.0.3:8089' \
    '-A DOCKER ! -i br-aaa -p tcp -m tcp --dport 8443 -j DNAT --to-destination 172.18.0.3:8443' \
    '-A DOCKER ! -i br-aaa -p tcp -m tcp --dport 8446 -j DNAT --to-destination 172.18.0.3:8446' \
    '-A DOCKER -d 127.0.0.1/32 ! -i br-aaa -p tcp -m tcp --dport 5432 -j DNAT --to-destination 172.18.0.2:5432' > "$stubs/iptables.nat"
  printf '%s\n' \
    'LISTEN 0 4096 0.0.0.0:8089 0.0.0.0:* users:(("docker-proxy",pid=11,fd=4))' \
    'LISTEN 0 4096 [::]:8089 [::]:* users:(("docker-proxy",pid=12,fd=4))' \
    'LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("docker-proxy",pid=13,fd=4))' \
    'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))' > "$stubs/ss"
}
fw_run() { STUB_DIR="$stubs" PATH="$stubs/bin:$PATH" bash "$FW" "$@" 2>&1; }

fx_reset
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -qE '^FAIL'; then ok "check: a healthy IPv4 box passes"; else fail "check: healthy box failed (exit $rc)" "$out"; fi
if printf '%s\n' "$out" | grep -q 'port 8443 is published and open' && ! printf '%s\n' "$out" | grep -q 'port 5432'; then ok "check: lists published DNAT ports and skips the loopback one"; \
else fail "check: published ports are wrong" "$out"; fi

fx_reset
printf '%s\n' '-N DOCKER-USER' '-A DOCKER-USER -j RETURN' '-A DOCKER-USER -m conntrack --ctstate DNAT -j TAK-DOCKER-FW' > "$stubs/iptables.docker-user"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv4: TAK-DOCKER-FW is not the first rule'; then ok "check: the chain hooked second is a failure"; \
else fail "check: a chain that is not first must fail (exit $rc)" "$out"; fi

fx_reset
rm -f "$stubs/iptables.hook"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv4: no DOCKER-USER chain'; then ok "check: no DOCKER-USER chain is a failure"; \
else fail "check: a missing chain must fail (exit $rc)" "$out"; fi

fx_reset
out=$(fw_run check 8089 8443); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv4: TAK-DOCKER-FW lets through 8089 8443 8446'; then ok "check: a chain that lets through a different port set fails"; \
else fail "check: a different port set must fail (exit $rc)" "$out"; fi

fx_reset
out=$(fw_run check 8089 8443 8446 8444); rc=$?
if [ "$rc" -eq 1 ]; then ok "check: the chain not matching the asked ports fails also when the extra port is not published"; else fail "check: expected exit 1 (exit $rc)" "$out"; fi

# IPv6 without a Docker ip6tables chain: a docker-proxy on [::] is reached through the host firewall.
fx_reset
printf '%s\n' 'LISTEN 0 4096 [::]:8089 [::]:* users:(("docker-proxy",pid=12,fd=4))' \
  'LISTEN 0 4096 [::]:5432 [::]:* users:(("docker-proxy",pid=14,fd=4))' > "$stubs/ss"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv6: docker-proxy listens on \[::\]:5432 and no ufw is active'; then ok "check: IPv6 docker-proxy on a closed port with no ufw is a failure"; \
else fail "check: IPv6 exposure with no ufw must fail (exit $rc)" "$out"; fi
touch "$stubs/ufw-active"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q 'ok   IPv6: docker-proxy listens on \[::\]:5432; ufw is active'; then ok "check: IPv6 docker-proxy behind an active ufw passes"; \
else fail "check: IPv6 behind ufw must pass (exit $rc)" "$out"; fi

# IPv6 with Docker's own ip6tables chain: same checks as IPv4.
fx_reset
touch "$stubs/ip6tables.hook" "$stubs/ip6tables.chain"
cp "$stubs/iptables.docker-user" "$stubs/ip6tables.docker-user"
cp "$stubs/iptables.fw" "$stubs/ip6tables.fw"
cp "$stubs/iptables.nat" "$stubs/ip6tables.nat"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q 'ok   IPv6: TAK-DOCKER-FW is the first rule in DOCKER-USER'; then ok "check: IPv6 chain hooked first passes"; \
else fail "check: healthy IPv6 chain failed (exit $rc)" "$out"; fi
printf '%s\n' '-N DOCKER-USER' '-A DOCKER-USER -j RETURN' > "$stubs/ip6tables.docker-user"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv6: TAK-DOCKER-FW is not the first rule'; then ok "check: IPv6 DOCKER-USER with no hook is a failure"; \
else fail "check: an unhooked IPv6 chain must fail (exit $rc)" "$out"; fi

# The box seen in the stranger test (ops #2493): Docker has an ip6tables chain with no IPv6 NAT, so IPv6 ports go
# through docker-proxy, which the chain never sees. A port that is not wanted (7777) is open over IPv6.
fx_reset
touch "$stubs/ip6tables.hook" "$stubs/ip6tables.chain"
cp "$stubs/iptables.docker-user" "$stubs/ip6tables.docker-user"
cp "$stubs/iptables.fw" "$stubs/ip6tables.fw"
printf '%s\n' '-N DOCKER' > "$stubs/ip6tables.nat"
printf '%s\n' \
  'LISTEN 0 4096 [::]:8089 [::]:* users:(("docker-proxy",pid=12,fd=4))' \
  'LISTEN 0 4096 [::]:8443 [::]:* users:(("docker-proxy",pid=15,fd=4))' \
  'LISTEN 0 4096 [::]:8446 [::]:* users:(("docker-proxy",pid=16,fd=4))' \
  'LISTEN 0 4096 [::]:7777 [::]:* users:(("docker-proxy",pid=17,fd=4))' > "$stubs/ss"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -q 'FAIL IPv6: docker-proxy listens on \[::\]:7777 and no ufw is active'; then \
  ok "check: an IPv6 docker-proxy port the chain cannot see is a failure even with the IPv6 chain in place"; \
else fail "check: IPv6 docker-proxy exposure with an IPv6 chain must fail (exit $rc)" "$out"; fi
if ! printf '%s\n' "$out" | grep -q 'warn IPv6: port .* is allowed but Docker publishes nothing'; then \
  ok "check: no 'publishes nothing' warning for ports docker-proxy serves over IPv6"; \
else fail "check: wrong 'publishes nothing' warning for IPv6" "$out"; fi
touch "$stubs/ufw-active"
out=$(fw_run check 8089 8443 8446); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q 'ok   IPv6: docker-proxy listens on \[::\]:7777; ufw is active'; then ok "check: the same IPv6 port behind an active ufw passes"; \
else fail "check: IPv6 docker-proxy behind ufw with an IPv6 chain must pass (exit $rc)" "$out"; fi

# apply: IPv4 always, IPv6 only when Docker has its ip6tables chain.
fx_reset
fw_run apply 8089 8443 8446 > "$stubs/apply.out"; rc=$?
if [ "$rc" -eq 0 ] && grep -q '^iptables -w -I DOCKER-USER 1 ' "$stubs/log" && ! grep -q '^ip6tables .*-A ' "$stubs/log" && grep -q 'IPv6: Docker has no ip6tables' "$stubs/apply.out"; then \
  ok "apply: no IPv6 rules and a plain note when Docker has no ip6tables chain"; else fail "apply: wrong calls without an IPv6 chain (exit $rc)" "$(cat "$stubs/log")"; fi
fx_reset
touch "$stubs/ip6tables.hook"
fw_run apply 8089 8443 8446 > "$stubs/apply.out"; rc=$?
if [ "$rc" -eq 0 ] && grep -q '^ip6tables -w -I DOCKER-USER 1 ' "$stubs/log" && [ "$(grep -c '^ip6tables -w -A TAK-DOCKER-FW -m conntrack --ctorigdstport' "$stubs/log")" -eq 3 ]; then \
  ok "apply: installs the IPv6 rule set when Docker has an ip6tables chain"; else fail "apply: no IPv6 rules (exit $rc)" "$(cat "$stubs/log")"; fi
fx_reset
touch "$stubs/ip6tables.hook" "$stubs/fail-v6"
fw_run apply 8089 8443 8446 > "$stubs/apply.out"; rc=$?
if [ "$rc" -eq 0 ] && grep -q '^iptables -w -I DOCKER-USER 1 ' "$stubs/log" && ! grep -q '^ip6tables -w -I DOCKER-USER' "$stubs/log" \
   && grep -q '^ip6tables -w -X TAK-DOCKER-FW' "$stubs/log"; then ok "apply: a failed IPv6 build is taken out again and the IPv4 rules stay"; \
else fail "apply: failed IPv6 build left half a chain (exit $rc)" "$(cat "$stubs/log")"; fi
fx_reset
touch "$stubs/ip6tables.hook" "$stubs/ip6tables.chain"
fw_run remove > "$stubs/apply.out"; rc=$?
if [ "$rc" -eq 0 ] && grep -q '^iptables -w -X TAK-DOCKER-FW' "$stubs/log" && grep -q '^ip6tables -w -X TAK-DOCKER-FW' "$stubs/log"; then ok "remove: takes out both families"; \
else fail "remove: did not take out both chains (exit $rc)" "$(cat "$stubs/log")"; fi
rm -rf "$stubs"

# --- the install script checks the result after it installs the rules
if grep -qE 'bash "\$FW_SCRIPT" check "\$\{OPEN_PORTS\[@\]\}"' "$INSTALL"; then ok "install script: runs the firewall check after installing the rules"; \
else fail "install script: must run 'tak-docker-firewall.sh check' after persist"; fi

[ "$fails" -eq 0 ] && echo "all docker port checks passed" || echo "$fails docker port check(s) failed"
[ "$fails" -eq 0 ]
