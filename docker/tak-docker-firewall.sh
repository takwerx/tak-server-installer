#!/bin/bash
#==========================================================================
# TAK Server Docker: firewall for published ports
#
# Docker publishes a port by writing its own iptables rules, ahead of ufw and
# firewalld, so a host firewall never sees that traffic. This script puts a
# small chain in Docker's own DOCKER-USER hook (the one place Docker leaves for
# the admin) that lets new connections reach only the ports you name and drops
# every other published port.
#
# Usage (as root):
#   tak-docker-firewall.sh apply PORT...    install the rules now
#   tak-docker-firewall.sh persist PORT...  install this script as a systemd service so
#                                            the rules come back after a reboot or a Docker restart
#   tak-docker-firewall.sh remove           take the rules out
#   tak-docker-firewall.sh print PORT...    show the iptables commands, change nothing
#   tak-docker-firewall.sh check [PORT...]  read-only report: is the chain hooked first, does it allow
#                                            exactly PORT..., which ports does Docker publish (DNAT rules),
#                                            and what is reachable over IPv6. Exit 1 if a port is exposed.
#
# Ports are host ports as published by `docker run -p`. Only new connections that
# Docker forwards (DNAT) from outside the box are checked. Loopback and traffic
# from Docker's own bridges are never touched. Binding a port to 127.0.0.1 in
# `docker run -p` is the first line of defence (it also covers IPv6); this chain
# is the second.
#
# IPv4 and IPv6: the chain goes into iptables, and also into ip6tables when Docker made a DOCKER-USER
# chain there (daemon.json "ipv6": true with ip6tables on). Without that chain Docker publishes an
# IPv6 port through its docker-proxy process, which is an ordinary listener, so ufw and the host's
# INPUT rules see it. `check` says which case a machine is in.
#==========================================================================

set -eu

CHAIN="TAK-DOCKER-FW"
HOOK="DOCKER-USER"
# The rule in DOCKER-USER that sends published-port traffic arriving from outside into our chain.
JUMP=(-m conntrack --ctstate DNAT -j "$CHAIN")
INSTALLED="/usr/local/sbin/tak-docker-firewall"
UNIT="/etc/systemd/system/tak-docker-firewall.service"

DRY=0

# fw TOOL ARGS...: run iptables or ip6tables (or print the command in a dry run).
fw() {
    local tool="$1"
    shift
    if [ "$DRY" = 1 ]; then
        echo "$tool $*"
    else
        "$tool" -w "$@"
    fi
}

check_ports() {
    local p
    for p in "$@"; do
        case "$p" in
            ''|*[!0-9]*) echo "Not a port number: $p" >&2; exit 2 ;;
        esac
        if [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
            echo "Not a port number: $p" >&2; exit 2
        fi
    done
}

# have_hook TOOL: the tool exists and Docker made its DOCKER-USER chain.
have_hook() {
    command -v "$1" >/dev/null 2>&1 && "$1" -w -n -L "$HOOK" >/dev/null 2>&1
}

unhook() {
    if [ "$DRY" = 1 ]; then
        fw "$1" -D "$HOOK" "${JUMP[@]}"
        return
    fi
    while "$1" -w -D "$HOOK" "${JUMP[@]}" 2>/dev/null; do :; done
}

# apply_one TOOL PORT...: build the chain for one address family and hook it first.
apply_one() {
    local tool="$1" p
    shift
    if [ "$DRY" = 1 ]; then
        fw "$tool" -N "$CHAIN"
    else
        "$tool" -w -N "$CHAIN" 2>/dev/null || "$tool" -w -F "$CHAIN" || return 1
    fi
    # Loopback and Docker's own bridges (containers calling the host's address) are never checked.
    fw "$tool" -A "$CHAIN" -i lo -j RETURN || return 1
    fw "$tool" -A "$CHAIN" -i docker0 -j RETURN || return 1
    fw "$tool" -A "$CHAIN" -i "br-+" -j RETURN || return 1
    fw "$tool" -A "$CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN || return 1
    for p in "$@"; do
        fw "$tool" -A "$CHAIN" -m conntrack --ctorigdstport "$p" -j RETURN || return 1
    done
    fw "$tool" -A "$CHAIN" -j DROP || return 1
    unhook "$tool"
    fw "$tool" -I "$HOOK" 1 "${JUMP[@]}" || return 1
}

# drop_one TOOL: take the hook and the chain of one address family out.
drop_one() {
    command -v "$1" >/dev/null 2>&1 || return 0
    "$1" -w -n -L "$HOOK" >/dev/null 2>&1 && unhook "$1"
    if "$1" -w -n -L "$CHAIN" >/dev/null 2>&1; then
        "$1" -w -F "$CHAIN"
        "$1" -w -X "$CHAIN"
    fi
    return 0
}

apply() {
    check_ports "$@"
    if [ "$DRY" != 1 ]; then
        command -v iptables >/dev/null || { echo "iptables is not installed" >&2; exit 1; }
        iptables -w -n -L "$HOOK" >/dev/null 2>&1 \
            || { echo "Chain $HOOK not found. Is Docker running (and not started with --iptables=false)?" >&2; exit 1; }
    fi
    apply_one iptables "$@"
    # IPv6: only where Docker itself routes IPv6 (it then has an ip6tables DOCKER-USER chain). A half-built
    # IPv6 chain is taken out again; the IPv4 rules stay.
    if [ "$DRY" = 1 ] || have_hook ip6tables; then
        if ! apply_one ip6tables "$@"; then
            echo "Could not install the IPv6 rules (ip6tables). Removing them; the IPv4 rules stay." >&2
            drop_one ip6tables
        fi
    else
        echo "IPv6: Docker has no ip6tables $HOOK chain on this machine, so no IPv6 rules are needed or installed."
        echo "      IPv6 ports reach containers through docker-proxy, which ufw sees. Run '$0 check' to look."
    fi
}

remove() {
    drop_one iptables
    drop_one ip6tables
}

# >>> fw-parse
# nat_published: reads `iptables -t nat -S DOCKER` on stdin and prints each host port a DNAT rule publishes
# (one per line, sorted). Rules that match only a loopback address publish nothing to the outside and are skipped.
nat_published() {
    awk '
        / -j DNAT/ {
            if ($0 ~ / -d 127\.[0-9.]+\/32 / || $0 ~ / -d ::1\/128 /) next
            for (i = 1; i <= NF; i++) if ($i == "--dport") print $(i + 1)
        }' | sort -un
}

# chain_ports: reads `iptables -S TAK-DOCKER-FW` on stdin and prints each port the chain lets through.
chain_ports() {
    sed -nE 's/.*--ctorigdstport ([0-9]+) -j RETURN$/\1/p' | sort -un
}

# proxy_ports FAMILY: reads `ss -H -ltnp` on stdin and prints each port a docker-proxy listens on for all
# addresses of FAMILY (v4 or v6). Listeners on loopback are skipped.
proxy_ports() {
    awk -v fam="$1" '
        /docker-proxy/ {
            host = $4
            port = $4
            sub(/.*:/, "", port)
            sub(/:[0-9]+$/, "", host)
            if (fam == "v6" && host ~ /^\[/ && host != "[::1]") print port
            if (fam == "v4" && host !~ /^\[/ && host !~ /^127\./) print port
        }' | sort -un
}
# <<< fw-parse

ufw_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

# hooked_first TOOL: the first rule of DOCKER-USER sends published-port traffic into our chain.
hooked_first() {
    "$1" -w -S "$HOOK" 2>/dev/null | grep -m1 '^-A' | grep -q -- "-j $CHAIN"
}

# v6_proxy_scan: a docker-proxy listening on [::] is an ordinary listener. DOCKER-USER never sees it, with or without
# our chain, so a port that is not in the wanted list is reachable over IPv6 unless the host firewall (ufw) stops it.
# Sets rc (a variable of check) to 1 when such a port is exposed.
v6_proxy_scan() {
    local port
    for port in $(ss -H -ltnp 2>/dev/null | proxy_ports v6 || true); do
        if printf '%s\n' "$want" | grep -qx "$port"; then
            continue
        fi
        if ufw_active; then
            echo "ok   IPv6: docker-proxy listens on [::]:$port; ufw is active and sees it (INPUT)"
        else
            echo "FAIL IPv6: docker-proxy listens on [::]:$port and no ufw is active: anyone can reach it. Bind it to 127.0.0.1 or turn on ufw"
            rc=1
        fi
    done
}

# check [PORT...]: read-only report. ok = fine, warn = look at it, FAIL = a published port is exposed.
check() {
    check_ports "$@"
    local rc=0 tool fam want have port ports proxy6
    want=$(printf '%s\n' "$@" | sed '/^$/d' | sort -un)
    proxy6=$(ss -H -ltnp 2>/dev/null | proxy_ports v6 || true)
    for tool in iptables ip6tables; do
        fam=IPv4
        [ "$tool" = ip6tables ] && fam=IPv6
        if ! have_hook "$tool"; then
            if [ "$tool" = iptables ]; then
                echo "FAIL $fam: no $HOOK chain (is Docker running with iptables on, and is iptables installed?)"
                rc=1
                continue
            fi
            echo "ok   $fam: Docker has no ip6tables $HOOK chain, so IPv6 ports go through docker-proxy (and the host firewall)"
            v6_proxy_scan
            continue
        fi
        if hooked_first "$tool"; then
            echo "ok   $fam: $CHAIN is the first rule in $HOOK"
        else
            echo "FAIL $fam: $CHAIN is not the first rule in $HOOK. Run: $0 persist PORT..."
            rc=1
            continue
        fi
        have=$("$tool" -w -S "$CHAIN" 2>/dev/null | chain_ports)
        if [ -z "$want" ] || [ "$have" = "$want" ]; then
            echo "ok   $fam: $CHAIN lets through $(printf '%s ' $have)"
        else
            echo "FAIL $fam: $CHAIN lets through $(printf '%s ' $have) but you asked for $(printf '%s ' $want)"
            rc=1
        fi
        ports=$("$tool" -w -t nat -S DOCKER 2>/dev/null | nat_published || true)
        for port in $ports; do
            if printf '%s\n' "$have" | grep -qx "$port"; then
                echo "ok   $fam: port $port is published and open"
            else
                echo "ok   $fam: port $port is published and closed to outside by $CHAIN"
            fi
        done
        for port in $want; do
            printf '%s\n' "$ports" | grep -qx "$port" && continue
            # IPv6 ports that docker-proxy serves are published too; the chain does not see them.
            if [ "$tool" = ip6tables ] && printf '%s\n' "$proxy6" | grep -qx "$port"; then continue; fi
            echo "warn $fam: port $port is allowed but Docker publishes nothing on it"
        done
        [ "$tool" = ip6tables ] && v6_proxy_scan
    done
    return "$rc"
}

persist() {
    check_ports "$@"
    [ "$#" -gt 0 ] || { echo "persist needs at least one port" >&2; exit 2; }
    command -v systemctl >/dev/null || { echo "systemd not found: run '$0 apply $*' after every boot instead" >&2; exit 1; }
    install -m 0755 "$(readlink -f "$0")" "$INSTALLED"
    cat > "$UNIT" <<EOF
[Unit]
Description=TAK Server Docker published-port firewall
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INSTALLED apply $*
ExecStop=$INSTALLED remove

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable tak-docker-firewall.service >/dev/null
    systemctl restart tak-docker-firewall.service
}

mode="${1:-}"
[ "$#" -gt 0 ] && shift
case "$mode" in
    apply)   apply "$@" ;;
    persist) persist "$@" ;;
    remove)  remove ;;
    print)   DRY=1; apply "$@" ;;
    check)   check "$@" ;;
    *) echo "Usage: $0 apply|persist|print PORT... | $0 check [PORT...] | $0 remove" >&2; exit 2 ;;
esac
