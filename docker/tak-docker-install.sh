#!/bin/bash
#==========================================================================
# TAK Server Docker Install — aligns with TAK Server Configuration Guide
#   Version 5.6 (December 2025): Section 6 "Containerized Installation (Docker)",
#   especially §6.2 "Building and Installing Container Images Using Docker".
#   Official PDF copy in this repo: ../docs/TAK_Server_Configuration_Guide.pdf
#
# Uses the official takserver-docker-*.zip from https://tak.gov — not the .deb/.rpm.
# After images exist, you can run stacks with this script (docker run) or
# docker/docker-compose.yml (docker compose).
#
# Usage:
#   ./tak-docker-install.sh [/path/to/takserver-docker[-hardened]-<version>.zip]
# With no argument it uses any takserver-docker-*.zip in ~/tak-docker (and asks which one when there
# are several; TAK_DOCKER_ZIP answers that question for unattended runs). A ZIP given by path can be anywhere; it is extracted into ~/tak-docker.
#==========================================================================

set -e

# Where this script lives, found before the first cd: the README runs it as ./docker/tak-docker-install.sh,
# and a relative $0 no longer points at the script once it has changed into the install folder.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"

# BEGIN old_hardened_zip
# The 5.7 hardened bundle (takserver-docker-hardened-5.7-*) builds its database image FROM registry1.dso.mil (Iron Bank).
# Iron Bank now refuses an anonymous pull, so that build stops at its first step. 5.8 and later hardened bundles use
# public base images and build fine, and so does the standard 5.7 bundle. (ops #2435)
# old_hardened_zip NAME: succeeds (0) when NAME is a 5.7 hardened ZIP.
old_hardened_zip() {
    case "$1" in
        takserver-docker-hardened-5.7[-.]*) return 0 ;;
    esac
    return 1
}
# Print why a 5.7 hardened ZIP is refused, on stderr.
old_hardened_zip_msg() {
    echo "$1 is the 5.7 hardened bundle. Its database image comes from Iron Bank (registry1.dso.mil), which no longer lets this installer pull it, so the install would stop at the first build." >&2
    echo "  Use the standard 5.7 ZIP (takserver-docker-5.7-RELEASE-NN.zip) or the 5.8 or later hardened ZIP (takserver-docker-hardened-5.8-RELEASE-NN.zip) from https://tak.gov." >&2
}
# END old_hardened_zip

# BEGIN zip_arg
# Print the full path of the ZIP the user named (first argument). Print nothing when none was named. Return 1 with a message on stderr when the file is missing, is not a takserver-docker ZIP, or is the 5.7 hardened ZIP.
zip_arg() {
    local z="${1:-}"
    [ -n "$z" ] || return 0
    if [ ! -f "$z" ]; then
        echo "ZIP not found: $z" >&2
        return 1
    fi
    if old_hardened_zip "$(basename "$z")"; then
        old_hardened_zip_msg "$(basename "$z")"
        return 1
    fi
    case "$(basename "$z")" in
        takserver-docker-*.zip) ;;
        *) echo "$(basename "$z") is not a TAK Server Docker ZIP (expected takserver-docker-*.zip or takserver-docker-hardened-*.zip)." >&2
           return 1 ;;
    esac
    readlink -f "$z"
}
# END zip_arg

case "${1:-}" in
    -h|--help) sed -n '/^# Usage:/,/^#====/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "Unknown option: $1 (try --help)" >&2; exit 1 ;;
esac
# Resolved here, before the script changes folder, so a relative path still points at the right file.
NAMED_ZIP=$(zip_arg "${1:-}") || exit 1

RED='\033[0;31m'
GRN='\033[0;32m'
YEL='\033[1;33m'
CYN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GRN}[+]${NC} $1"; }
warn() { echo -e "${YEL}[!]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1" >&2; }   # stderr, like the other Docker scripts: the name checks throw stdout away (ops #795)
step() { echo -e "\n${CYN}=== STEP $1 ===${NC}"; }

# BEGIN as_root
# Run a command as root: directly when the script already runs as root, through sudo otherwise.
# Needed for ownership changes (chown/chgrp to another user or group), which a normal user cannot make.
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}
# END as_root
# BEGIN stale_db_lock
# A reboot or "docker restart" does not stop PostgreSQL first, so its socket lock file stays in the database container. At the next
# start PostgreSQL gets the same small process numbers again, takes the file for a second server and does not start (ops #2964).
# Every database container runs db-utils/configureInDocker.sh from the folder mounted at /opt/tak, old containers too, so the clean-up
# goes into that file. The line acts only as process 1, which means a new container start: no PostgreSQL can be running there yet.
# The same block is in docker/tak-docker-update-db.sh and docker/tak-docker-enable-enrollment.sh (the CI check
# .github/ci/test_docker_stale_lock.sh fails if the copies differ). Argument: the folder mounted at /opt/tak. Safe to run again.
guard_stale_db_lock() {
    local script="$1/db-utils/configureInDocker.sh" tmp="" line run=""
    # shellcheck disable=SC2016  # the line is written into the script as it is
    line='[ "$$" != 1 ] || rm -f /run/postgresql/.s.PGSQL.*.lock /tmp/.s.PGSQL.*.lock  # stale-db-lock (ops #2964)'
    if [ ! -f "$script" ]; then
        warn "No $script: the guard against a stale PostgreSQL lock file was not added."
        return 0
    fi
    if grep -qF 'stale-db-lock' "$script" 2>/dev/null; then
        accept_guarded_script "$1" "$line"
        return
    fi
    # Written into the same file, so its owner, group and mode stay. sudo only when this user cannot write it.
    [ -w "$script" ] || run=as_root
    # head and tail keep every other byte, also a missing newline at the end: the health check's checksum depends on it.
    if tmp=$(mktemp -d) && $run cat "$script" > "$tmp/old" \
        && if head -n 1 "$tmp/old" | grep -q '^#!'; then
               { head -n 1 "$tmp/old"; printf '%s\n' "$line"; tail -n +2 "$tmp/old"; } > "$tmp/new"
           else
               { printf '%s\n' "$line"; cat "$tmp/old"; } > "$tmp/new"
           fi \
        && grep -qF 'stale-db-lock' "$tmp/new" && bash -n "$tmp/new"; then
        if $run tee "$script" < "$tmp/new" > /dev/null; then
            rm -rf "$tmp"
            log "Added the stale lock guard to $script (PostgreSQL starts again after a reboot)."
            accept_guarded_script "$1" "$line"
            return
        fi
        $run tee "$script" < "$tmp/old" > /dev/null
    fi
    rm -rf "$tmp"
    err "Could not add the stale lock guard to $script, so PostgreSQL may not start after a reboot. Run this script again with sudo."
    return 1
}
# The hardened TAK Server health check compares the script with a saved checksum, so a box that saved it before the guard shows
# "unhealthy". Replace that checksum only if it is the checksum of this file without the guard line: any other change stays flagged.
accept_guarded_script() {
    local script="$1/db-utils/configureInDocker.sh" list tmp old new run entry='[ *]/opt/tak/db-utils/configureInDocker\.sh'
    tmp=$(mktemp -d) || return 1
    if [ "$(sed -n 2p "$script")" = "$2" ]; then
        { head -n 1 "$script"; tail -n +3 "$script"; } > "$tmp/plain"
    elif [ "$(sed -n 1p "$script")" = "$2" ]; then
        tail -n +2 "$script" > "$tmp/plain"
    else
        rm -rf "$tmp"
        return 0
    fi
    old=$(sha256sum < "$tmp/plain" | cut -d ' ' -f 1)
    new=$(sha256sum < "$script" | cut -d ' ' -f 1)
    for list in "$1"/health/*/critical_file_checksums.txt; do
        grep -q "^$old $entry\$" "$list" 2>/dev/null || continue
        run=""
        [ -w "$list" ] || run=as_root
        if ! { sed "s|^$old\( $entry\)\$|$new\1|" "$list" > "$tmp/list" && $run tee "$list" < "$tmp/list" > /dev/null; }; then
            rm -rf "$tmp"
            err "Could not update $list, so TAK Server may show unhealthy. Run this script again with sudo."
            return 1
        fi
        log "Updated the saved checksum in $list."
    done
    rm -rf "$tmp"
}
# END stale_db_lock

# BEGIN unattended
# Runs without a person at the keyboard (cloud-init, Ansible, CI; ops #794). Three things used to need a terminal: the interface question,
# the ZIP question (only when several ZIPs are in the folder) and `docker exec -it`, which stops with "the input device is not a TTY".
# TAK_INTERFACE and TAK_DOCKER_ZIP answer the two questions up front. With a terminal nothing changes.

# Prints "-it" when the script has a terminal to give the container, and nothing when it has none.
exec_tty_flags() {
    if [ -t 0 ]; then echo "-it"; fi
}

# Prints the 0-based position of the wanted interface in the list. WANT is a name (eth0) or an IPv4 address. Each other argument is
# "NAME ADDRESS". Prints nothing and returns 1 when none matches.
iface_index() {
    local want="$1" i=0 line
    shift
    for line in "$@"; do
        case " $line " in *" $want "*) echo "$i"; return 0 ;; esac
        i=$((i + 1))
    done
    return 1
}

# Prints the 0-based position of the wanted ZIP in the list. WANT is a file name or a full path. Each other argument is a full path.
# Prints nothing and returns 1 when none matches.
zip_index() {
    local want="$1" i=0 z
    shift
    for z in "$@"; do
        if [ "$z" = "$want" ] || [ "$(basename "$z")" = "$want" ]; then echo "$i"; return 0; fi
        i=$((i + 1))
    done
    return 1
}
# END unattended

# BEGIN server_names
# The names in the TAK Server certificate (ops #789). ATAK checks the address a user types against the names in the server certificate on
# 8446 and refuses the sign-in when it is not there ("The TAK Server's identity could not be verified"). makeCert.sh puts one name in:
# the name it is given, which here is takserver, so only "takserver" worked. These two functions add the addresses and names the users type.
# The same functions are in docker/tak-docker-enable-enrollment.sh, for installs made before (the CI check test_docker_server_names.sh
# fails if the two copies differ). Both need $DOCKER and err.

# Prints the extra name lines (IP.2, DNS.2, ...) for a list of IPv4 addresses and host names split by commas or spaces. takserver is the
# first name already (DNS.1), so it and repeats are skipped. Prints nothing and returns 1 for anything else (an IPv6 address, a * name, a space).
server_alt_lines() {
    local list="${1//,/ }" item lower o ip=1 dns=1 seen=" takserver " out=""
    for item in $list; do
        lower=$(printf '%s' "$item" | tr 'A-Z' 'a-z')
        case "$seen" in *" $lower "*) continue ;; esac
        if [[ "$item" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
            for o in 1 2 3 4; do
                [ "$((10#${BASH_REMATCH[$o]}))" -le 255 ] || { err "'$item' is not an IP address (a part is over 255)."; return 1; }
            done
            ip=$((ip + 1)); out+="IP.${ip} = ${item}"$'\n'
        elif [[ "$item" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; then
            dns=$((dns + 1)); out+="DNS.${dns} = ${item}"$'\n'
        else
            err "'$item' is not an IPv4 address or a host name (letters, digits, dots and dashes only)."; return 1
        fi
        seen+="$lower "
    done
    printf '%s' "$out"
}

# Makes the server certificate (takserver.pem, .key, .jks, .p12) in the TAK Server container with "takserver" and the given names in
# its name list. Arguments: CONTAINER NAMES. It runs a copy of the bundle's makeCert.sh with the extra lines added to the name list
# (the bundle's own file is not changed). Checks the result by reading the names back: makeCert.sh exits 0 even when it fails.
make_server_cert() {
    local container="$1" lines name shown
    lines=$(server_alt_lines "${2:-}") || return 1
    $DOCKER exec -u root -e ALT_LINES="$lines" -e MATCH='$ALTNAMEFIELD = $SNAME' "$container" bash -c '
        cd /opt/tak/certs || exit 2
        n=0
        while IFS= read -r l || [ -n "$l" ]; do
            printf "%s\n" "$l"
            if [ "$l" = "$MATCH" ]; then n=$((n + 1)); [ -z "$ALT_LINES" ] || printf "%s\n" "$ALT_LINES"; fi
        done < makeCert.sh > makeCert-names.sh
        if [ "$n" -ne 1 ]; then echo "makeCert.sh has an unexpected name list (found the marker $n times)"; rm -f makeCert-names.sh; exit 3; fi
        chmod 755 makeCert-names.sh
        ./makeCert-names.sh server takserver
        rc=$?
        rm -f makeCert-names.sh
        exit $rc' || { err "makeCert.sh could not make the server certificate."; return 1; }
    $DOCKER exec -u root "$container" test -s /opt/tak/certs/files/takserver.jks \
        || { err "makeCert.sh did not make takserver.jks."; return 1; }
    shown=$($DOCKER exec -u root "$container" openssl x509 -noout -ext subjectAltName -in /opt/tak/certs/files/takserver.pem 2>/dev/null)
    for name in $(printf '%s' "$lines" | sed 's/^[A-Z]*\.[0-9]* = //'); do
        case "$shown" in
            *"$name"*) ;;
            *) err "The server certificate does not name $name. Its names: ${shown//$'\n'/ }"; return 1 ;;
        esac
    done
}
# END server_names
# BEGIN wal_archive
# ops #862. TAK's database config (tak/db-utils/postgresql.conf in the 5.8 bundles) switches WAL archiving on and copies each finished
# WAL segment to /var/lib/postgresql/archivedir. Nothing in the bundle or the image makes that folder, so every copy fails, and
# PostgreSQL keeps every segment it could not archive: the disk fills up over time. Nothing was ever archived, so nothing is lost by
# changing it. archive_command '/bin/true' is how the PostgreSQL manual says to switch archiving off without a restart: PostgreSQL then
# counts each segment as archived and recycles it. Used by tak-docker-install.sh (before the database first starts) and by
# docker/tak-docker-fix-wal.sh (for installs made before); the CI check .github/ci/test_docker_wal.sh fails if the two copies differ.
WAL_NOOP_COMMAND='/bin/true'

# 0 when the config file $1 archives into the missing folder and no other file of the bundle folder $2 makes that folder.
wal_conf_broken() {
    local conf="$1" bundle="$2" other
    [ -f "$conf" ] || return 1
    grep -Eq '^[[:space:]]*archive_mode[[:space:]]*=[[:space:]]*(on|always)([[:space:]#]|$)' "$conf" || return 1
    grep -Eq '^[[:space:]]*archive_command[[:space:]]*=.*/var/lib/postgresql/archivedir' "$conf" || return 1
    # A newer TAK image that makes the folder itself (a script or Dockerfile that names it) needs no change.
    other=$(grep -rIl 'archivedir' "$bundle/docker" "$bundle/tak/db-utils" 2>/dev/null | grep -v '/postgresql\.conf$' || true)
    [ -z "$other" ]
}

# Sets archive_command in the config file $1 to the no-op. Returns 1, and changes nothing, when there is nothing to fix.
wal_conf_patch() {
    local conf="$1" bundle="$2" tmp
    wal_conf_broken "$conf" "$bundle" || return 1
    tmp=$(mktemp) || return 1
    sed -E "s|^([[:space:]]*archive_command[[:space:]]*=[[:space:]]*)'[^']*archivedir[^']*'|\1'${WAL_NOOP_COMMAND}'|" "$conf" > "$tmp"
    if grep -q "archive_command[[:space:]]*=[[:space:]]*'${WAL_NOOP_COMMAND}'" "$tmp"; then
        cat "$tmp" > "$conf" 2>/dev/null || as_root tee "$conf" < "$tmp" > /dev/null
    fi
    rm -f "$tmp"
    grep -q "^[[:space:]]*archive_command[[:space:]]*=[[:space:]]*'${WAL_NOOP_COMMAND}'" "$conf"
}
# END wal_archive

echo ""
echo "============================================="
echo "  TAK Server Docker Install"
echo "  Official takserver-docker-*.zip workflow"
echo "============================================="
echo ""

#----------------------------------------------------------------------
# Configuration - edit these before running
#----------------------------------------------------------------------
CA_NAME="Yankee1"
INTERMEDIATE_CA_NAME="${CA_NAME}-Intermediate"   # signs the server and client certificates, and the certificates ATAK users enroll for on 8446
ADMIN_CERT="admin"
CERT_PASS="atakatak"                       # default TAK cert password
INSTALL_DIR="${HOME}/tak-docker"           # working directory
FEDERATION_PORTS=false                     # true = open the federation ports 8444, 9000, 9001 to the network (most servers never use them)
PERSIST_DB=true                            # true = mount ${INSTALL_DIR}/tak-db-data (hardened images keep the DB there; standard images keep it inside the container)
# Docker brings both containers back after a reboot or a Docker restart (ops #2549). "unless-stopped" still leaves them down after you stop
# them on purpose (docker stop, tak-docker-stop.sh). "no" is the old behavior: start them by hand with docker start.
RESTART_POLICY="unless-stopped"
# Standard 5.6/5.7 bundles build the DB image FROM postgres:15.1 (Debian bullseye),
# whose PostgreSQL apt repo is retired, so that build fails. The installer swaps
# that base for this one (same PostgreSQL 15). Set to "" to build the bundle as-is.
DB_BASE_IMAGE="postgres:15-bookworm"

# cert-metadata.sh values
COUNTRY="US"
STATE="CA"
CITY="SANDIEGO"
ORGANIZATION="NSW"
ORGANIZATIONAL_UNIT="CTT"

#----------------------------------------------------------------------
# 0. Prerequisites
#----------------------------------------------------------------------
step "0: Prerequisites"

install_docker_apt() {
    sudo apt-get update
    # docker-buildx gives docker.io BuildKit. Without it Docker uses the legacy
    # builder, which leaves ARG TARGETARCH empty in the 5.8 hardened Dockerfiles.
    sudo apt-get install -y docker.io docker-buildx
    sudo systemctl enable --now docker
}

# Rocky, RHEL, Alma and CentOS do not ship Docker. "dnf install docker" there installs podman-docker, a shim that runs Podman
# under the name "docker" and has no docker.service, so "systemctl enable --now docker" failed (ops #727). These hosts get Docker CE
# from Docker's own repo. Fedora has a repo of its own. Any other dnf host (Amazon Linux, for example) keeps its distro "docker".
# BEGIN docker_engine (the CI check .github/ci/test_docker_engine.sh runs exactly these functions)
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"

# True when the "docker" command is Podman's Docker-compatible shim (the podman-docker package), not Docker.
docker_is_podman() {
    local out
    command -v docker &>/dev/null || return 1
    out="$(docker --version 2>&1; readlink -f "$(command -v docker)" 2>/dev/null)"
    case "$out" in
        *[Pp]odman*) return 0 ;;
    esac
    return 1
}

# Prints rhel or fedora: the folder of Docker's repo for this OS. Prints nothing for any other OS.
docker_ce_repo_flavor() {
    local id="" like=""
    if [ -r "$OS_RELEASE_FILE" ]; then
        # shellcheck source=/dev/null
        id=$(. "$OS_RELEASE_FILE" && echo "${ID:-}")
        # shellcheck source=/dev/null
        like=$(. "$OS_RELEASE_FILE" && echo "${ID_LIKE:-}")
    fi
    # Rocky and Alma list fedora in ID_LIKE too, so the OS's own ID is checked first.
    if [ "$id" = fedora ]; then
        echo fedora
        return 0
    fi
    case " $id $like " in
        *" rhel "*|*" centos "*) echo rhel ;;
    esac
    return 0
}

install_docker_dnf() {
    local flavor
    flavor=$(docker_ce_repo_flavor)
    if [ -n "$flavor" ]; then
        log "Installing Docker CE from Docker's repo (download.docker.com/linux/${flavor})"
        command -v curl &>/dev/null || sudo dnf install -y curl
        sudo curl -fsSL "https://download.docker.com/linux/${flavor}/docker-ce.repo" -o /etc/yum.repos.d/docker-ce.repo || {
            err "Could not download Docker's repo file from download.docker.com. Check this machine's internet access, then re-run."
            return 1
        }
        # podman-docker owns /usr/bin/docker and conflicts with Docker CE. Podman itself stays installed.
        if rpm -q podman-docker &>/dev/null; then
            warn "Removing podman-docker (a stand-in for the docker command). Podman itself stays."
            sudo dnf remove -y podman-docker
        fi
        sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    else
        sudo dnf install -y docker
        sudo dnf install -y docker-buildx-plugin || warn "docker-buildx-plugin not available from the enabled repos."
    fi
    # Never call enable on a service that is not there: say what is wrong instead of a bare systemctl error.
    if ! systemctl cat docker.service &>/dev/null; then
        err "No docker.service after the install, so this is not Docker (a Podman stand-in has none)."
        echo "  Install Docker CE for this OS (https://docs.docker.com/engine/install/), then re-run."
        return 1
    fi
    sudo systemctl enable --now docker
}
# END docker_engine

# Docker
NEED_DOCKER=0
if ! command -v docker &>/dev/null; then
    warn "Docker not found. Installing..."
    NEED_DOCKER=1
elif docker_is_podman; then
    warn "The docker command on this machine is Podman's stand-in (podman-docker), not Docker. TAK Server's Docker install needs Docker."
    if ! command -v dnf &>/dev/null; then
        err "Remove the podman-docker package and install Docker for this OS (https://docs.docker.com/engine/install/), then re-run."
        exit 1
    fi
    NEED_DOCKER=1
fi
if [ "$NEED_DOCKER" -eq 1 ]; then
    if command -v apt-get &>/dev/null; then
        install_docker_apt
    elif command -v dnf &>/dev/null; then
        install_docker_dnf || exit 1
    else
        err "Install Docker manually for this OS, then re-run."
        exit 1
    fi
    sudo usermod -aG docker "$USER"
    err "Docker installed. Log out and back in, then re-run this script."
    exit 1
fi
log "Docker: $(docker --version)"

# BEGIN ram_check
# Warn (never stop) when the machine has under 8 GB of RAM: TAK Server runs several JVMs beside PostgreSQL
# and a small machine tends to run out of memory. MemTotal reads a bit under the sticker size, so the
# limit is 7,500,000 kB. MEMINFO can point at another file (the CI check does).
ram_check() {
    local mem_kb
    mem_kb=$(awk '/^MemTotal:/ {print $2}' "${MEMINFO:-/proc/meminfo}" 2>/dev/null)
    if [ "${mem_kb:-0}" -gt 0 ] && [ "$mem_kb" -lt 7500000 ]; then
        warn "Only $((mem_kb / 1024)) MB of RAM. TAK Server needs 8 GB or more and may fail to start or be stopped for lack of memory."
    fi
}
# END ram_check
ram_check

# Check we can run docker without sudo
if ! docker info &>/dev/null; then
    warn "Cannot run docker without sudo. Trying with sudo for this session..."
    DOCKER="sudo docker"
else
    DOCKER="docker"
fi

# "-it" for the `docker exec` lines when a person is at a terminal, nothing when not (cloud-init, Ansible, CI), so they do not stop with
# "the input device is not a TTY" (ops #794).
EXEC_TTY=$(exec_tty_flags)

# BuildKit (docker buildx). The 5.8 hardened Dockerfiles read ARG TARGETARCH,
# which only BuildKit fills in; the legacy builder leaves it empty and the
# database image build fails on a 404 for the PostgreSQL repo package.
# Try to install it here; step 6 stops only if the bundle needs it (5.6/5.7
# built fine on the legacy builder, so they only get a warning).
HAVE_BUILDX=0
if ! $DOCKER buildx version &>/dev/null; then
    warn "Docker buildx (BuildKit) not found. Installing..."
    if command -v apt-get &>/dev/null; then
        sudo apt-get install -y docker-buildx || sudo apt-get install -y docker-buildx-plugin || true
    elif command -v dnf &>/dev/null; then
        sudo dnf install -y docker-buildx-plugin || true
    fi
fi
if $DOCKER buildx version &>/dev/null; then
    HAVE_BUILDX=1
    log "Docker buildx: $($DOCKER buildx version | head -1)"
else
    warn "Docker buildx (BuildKit) is not available. TAK Server 5.8 images need it; older bundles build without it."
fi

# Required tools
if command -v apt-get &>/dev/null; then
    for cmd in openssl unzip; do
        if ! command -v "$cmd" &>/dev/null; then
            warn "Installing $cmd..."
            sudo apt-get install -y "$cmd"
        fi
    done
elif command -v dnf &>/dev/null; then
    for cmd in openssl unzip; do
        if ! command -v "$cmd" &>/dev/null; then
            warn "Installing $cmd..."
            sudo dnf install -y "$cmd"
        fi
    done
else
    for cmd in openssl unzip; do
        if ! command -v "$cmd" &>/dev/null; then
            err "Missing required command: $cmd"
            exit 1
        fi
    done
fi

# A re-run replaces the DB container. The standard images keep the database
# inside that container (not in tak-db-data), so a re-run would wipe it.
EXISTING_DB=$($DOCKER ps -a --format '{{.Names}}' | grep '^takserver-db-' || true)
if [ -n "$EXISTING_DB" ]; then
    err "TAK database container already exists: $(echo $EXISTING_DB)"
    echo ""
    echo "  Re-running this installer would replace it and delete all TAK data."
    echo "  To change the 5432 binding on this install, follow 'Database port (5432)'"
    echo "  in DEPLOYMENT-GUIDE.md instead."
    echo "  For a clean reinstall: back up, then remove the old containers first:"
    echo "    docker rm -f takserver-<VERSION> takserver-db-<VERSION>"
    echo ""
    exit 1
fi
log "Prerequisites OK"

#----------------------------------------------------------------------
# 1. Locate TAK Server Docker ZIP
#----------------------------------------------------------------------
step "1: Locate TAK Server Docker ZIP"

mkdir -p "$INSTALL_DIR"

# The ZIP named on the command line, else every takserver docker ZIP in the install dir
ZIPS=()
if [ -n "$NAMED_ZIP" ]; then
    ZIPS=("$NAMED_ZIP")
else
    while IFS= read -r f; do
        ZIPS+=("$f")
    done < <(ls "${INSTALL_DIR}"/takserver-docker-*.zip 2>/dev/null)
fi

# A 5.7 hardened ZIP found in the folder is left out (it cannot build). If it was the only one, say why and stop.
# TAK_DOCKER_ZIP cannot bring it back: it only picks from the ZIPs that are left.
# BEGIN drop_old_hardened
drop_old_hardened() {  # ZIP paths -> prints the ones that can build; prints a notice on stderr for each one left out
    local f
    for f in "$@"; do
        if old_hardened_zip "$(basename "$f")"; then
            old_hardened_zip_msg "$(basename "$f")"
        else
            echo "$f"
        fi
    done
}
# END drop_old_hardened
if [ ${#ZIPS[@]} -gt 0 ]; then
    ALL_ZIPS=("${ZIPS[@]}")
    ZIPS=()
    while IFS= read -r f; do
        if [ -n "$f" ]; then ZIPS+=("$f"); fi
    done < <(drop_old_hardened "${ALL_ZIPS[@]}")
    if [ ${#ZIPS[@]} -eq 0 ]; then
        err "Every TAK Server ZIP in ${INSTALL_DIR} is a 5.7 hardened ZIP, which cannot be installed."
        exit 1
    fi
fi

if [ ${#ZIPS[@]} -eq 0 ]; then
    err "No takserver-docker-*.zip found in ${INSTALL_DIR}"
    echo ""
    echo "  Download any TAK Server Docker release from https://tak.gov"
    echo "  and place the ZIP in: ${INSTALL_DIR}/"
    echo "  or pass its path:     $0 /path/to/takserver-docker-<version>.zip"
    echo ""
    echo "  Examples:"
    echo "    takserver-docker-5.6-RELEASE-57.zip"
    echo "    takserver-docker-5.7-RELEASE-43.zip"
    echo "    takserver-docker-hardened-5.8-RELEASE-75.zip"
    echo ""
    exit 1
elif [ ${#ZIPS[@]} -eq 1 ]; then
    TAK_ZIP="${ZIPS[0]}"
else
    echo "Multiple TAK Server ZIPs found:"
    for i in "${!ZIPS[@]}"; do
        echo "  $((i+1))) $(basename "${ZIPS[$i]}")"
    done
    echo ""
    if [ -n "${TAK_DOCKER_ZIP:-}" ]; then
        ZIP_SEL=$(zip_index "$TAK_DOCKER_ZIP" "${ZIPS[@]}") || { err "TAK_DOCKER_ZIP=${TAK_DOCKER_ZIP} is not one of the ZIPs listed above (use the file name)."; exit 1; }
    else
        ZIP_EOF=0
        read -r -p "Select ZIP to install [1]: " ZIP_SEL || ZIP_EOF=1
        if [ "$ZIP_EOF" = 1 ]; then
            err "More than one ZIP is in ${INSTALL_DIR} and there is no terminal to choose one."
            echo "  Set TAK_DOCKER_ZIP to the file name, for example: TAK_DOCKER_ZIP=$(basename "${ZIPS[0]}") ./docker/tak-docker-install.sh"
            exit 1
        fi
        ZIP_SEL=${ZIP_SEL:-1}
        ZIP_SEL=$((ZIP_SEL - 1))
    fi
    TAK_ZIP="${ZIPS[$ZIP_SEL]}"
fi

log "Using: $(basename "$TAK_ZIP")"

#----------------------------------------------------------------------
# 2. Network interface selection
#----------------------------------------------------------------------
step "2: Select Network Interface"

echo "Available interfaces:"
IFACES=()
while IFS= read -r line; do
    IFACES+=("$line")
done < <(ip -o -4 addr show | awk '{print $2, $4}' | grep -v "^lo " | sed 's|/.*||')

if [ ${#IFACES[@]} -eq 0 ]; then
    err "No network interfaces with IPv4 found"
    exit 1
fi

for i in "${!IFACES[@]}"; do
    echo "  $((i+1))) ${IFACES[$i]}"
done

echo ""
if [ -n "${TAK_INTERFACE:-}" ]; then
    NIC_SEL=$(iface_index "$TAK_INTERFACE" "${IFACES[@]}") || { err "TAK_INTERFACE=${TAK_INTERFACE} is not one of the interfaces listed above (use a name such as eth0, or its address)."; exit 1; }
else
    NIC_EOF=0
    read -r -p "Select interface [1]: " NIC_SEL || NIC_EOF=1
    if [ "$NIC_EOF" = 1 ]; then
        echo ""
        warn "No terminal to answer on and TAK_INTERFACE is not set: using interface 1. Set TAK_INTERFACE (a name such as eth0, or its address) to choose."
    fi
    NIC_SEL=${NIC_SEL:-1}
    NIC_SEL=$((NIC_SEL - 1))
fi

SERVER_IP=$(echo "${IFACES[$NIC_SEL]}" | awk '{print $2}')
NIC_NAME=$(echo "${IFACES[$NIC_SEL]}" | awk '{print $1}')

if [ -z "$SERVER_IP" ]; then
    err "Could not determine IP address"
    exit 1
fi

log "Using: ${NIC_NAME} → ${SERVER_IP}"

#----------------------------------------------------------------------
# 2b. The address or name ATAK users will type (goes into the server certificate, ops #789)
#----------------------------------------------------------------------
# ATAK checks what a user types as the server address against the names in the server certificate, so an address that is not in it
# ends in "The TAK Server's identity could not be verified". This box's own address is always in it. Add the public address or the
# host name your users type (several: separate them with commas). Set TAK_SERVER_NAMES to skip the question.
if [ -z "${TAK_SERVER_NAMES:-}" ]; then
    echo ""
    echo "ATAK checks the address your users type against the server certificate."
    echo "Type the address or name they will use to reach this server (several: separate with commas)."
    echo "Examples: 203.0.113.10   tak.example.org"
    while :; do
        read -r -p "Address or name for ATAK users [${SERVER_IP}]: " TAK_SERVER_NAMES || true
        TAK_SERVER_NAMES=${TAK_SERVER_NAMES:-$SERVER_IP}
        server_alt_lines "${TAK_SERVER_NAMES},${SERVER_IP}" > /dev/null && break
        TAK_SERVER_NAMES=""
        [ -t 0 ] || exit 1
    done
fi
CERT_NAMES="${TAK_SERVER_NAMES},${SERVER_IP}"
CERT_NAME_LINES=$(server_alt_lines "$CERT_NAMES") || { err "TAK_SERVER_NAMES is not usable (see above)."; exit 1; }
CERT_NAMES_SHOWN="takserver $(printf '%s' "$CERT_NAME_LINES" | sed 's/^[A-Z]*\.[0-9]* = //' | tr '\n' ' ')"
log "The server certificate will name: ${CERT_NAMES_SHOWN}"

#----------------------------------------------------------------------
# 3. Extract ZIP
#----------------------------------------------------------------------
step "3: Extract TAK Server Docker ZIP"

cd "$INSTALL_DIR"

# A re-run after the old containers were removed used to unzip over the old tak/ folder: the new files landed on top of the
# old CoreConfig.xml, certificates and database files. Set that folder aside first, so the install starts clean and nothing
# is deleted (ops #1321).
# BEGIN set_aside_old_tak
set_aside_old_tak() {  # ZIP -> moves an old tak/ (and tak-db-data) out of the way as NAME.old-<date and time>; returns 1 if it cannot
    local zip="$1" top tak_path stamp item target moved=""
    top=$(unzip -Z1 "$zip" 2>/dev/null | head -1 | cut -d/ -f1)
    [ -n "$top" ] || return 0
    if [ "$top" = "tak" ]; then tak_path="tak"; else tak_path="$top/tak"; fi
    stamp=$(date +%Y%m%d-%H%M%S)
    for item in "$tak_path" "tak-db-data"; do
        [ -d "$item" ] || continue
        if [ "$item" = "tak-db-data" ] && [ "$PERSIST_DB" != true ]; then continue; fi
        # An empty folder holds nothing: remove it quietly (a failed earlier run can leave one)
        if rmdir "$item" 2>/dev/null; then continue; fi
        target="${item}.old-${stamp}"
        if [ -e "$target" ]; then
            err "Cannot set the old ${item} folder aside: ${INSTALL_DIR}/${target} already exists."
            echo "  Nothing was changed. Move or remove ${target}, then run this script again." >&2
            return 1
        fi
        if ! mv "$item" "$target" 2>/dev/null && ! as_root mv "$item" "$target"; then
            err "Could not move ${INSTALL_DIR}/${item} to ${INSTALL_DIR}/${target}."
            return 1
        fi
        moved="${moved} ${target}"
    done
    if [ -n "$moved" ]; then
        warn "An earlier install was found in ${INSTALL_DIR}. This run starts clean."
        for target in $moved; do
            echo "      kept as ${INSTALL_DIR}/${target} (nothing was deleted; move it back to restore it)"
        done
    fi
    return 0
}
# END set_aside_old_tak
set_aside_old_tak "$TAK_ZIP" || exit 1

log "Extracting $(basename "$TAK_ZIP")..."
unzip -o "$TAK_ZIP"

# Find extracted dir - could be takserver-docker-X.X-RELEASE-XX or similar.
# Use the top-level folder named inside the ZIP you chose, so another bundle extracted here earlier (a standard one
# next to a hardened one, or an older release) is never picked by mistake. (Fix from tranzmatt, PR #30.)
# BEGIN pick_tak_dir
pick_tak_dir() {  # ZIP -> the folder it extracted, relative to the current folder
    local dir
    dir=$(unzip -Z1 "$1" 2>/dev/null | head -1 | cut -d/ -f1)
    if [ -z "$dir" ] || [ ! -d "$dir/tak" ]; then
        dir=$(find . -maxdepth 1 -type d -name 'takserver-docker*' -print 2>/dev/null | sort -r | head -1)
    fi
    echo "$dir"
}
# END pick_tak_dir
TAK_DIR=$(pick_tak_dir "$TAK_ZIP")
if [ -z "$TAK_DIR" ]; then
    # Some ZIPs extract without a top-level directory
    if [ -d "tak" ]; then
        TAK_DIR="."
    else
        err "Could not find extracted directory. Contents of ${INSTALL_DIR}:"
        ls -la
        exit 1
    fi
fi

cd "$TAK_DIR"
log "Working directory: $(pwd)"

# The 5.8 hardened zip ships its shell scripts without the execute bit (tak/db-utils/configureInDocker.sh is -rw-rw-rw-).
# ./tak is bind-mounted over /opt/tak, so the containers see the files exactly as unzip left them and the database
# container fails with "permission denied". Make every script under tak/ executable (harmless for 5.6/5.7).
if [ -d "tak" ]; then
    find tak -type f -name '*.sh' -exec chmod +x {} +
    # The 5.8 hardened images run as non-root users in group 0 (tak:0 and postgres:0) and the bind mount hides the
    # ownership the image set up. Unzipped as root, tak/ is root:root with no group write, so TAK Server stops at
    # "tee: /opt/tak/logs/takserver.log: Permission denied" and "AccessDeniedException: TAKIgniteConfig.xml".
    # Give group 0 write access (harmless for 5.6/5.7, whose containers run as root).
    chmod -R g+rwX tak
    # Unzipped by a normal user, tak/ belongs to that user's own group, not group 0, so the write access above would
    # not reach the containers. Hand the group to 0 (needs root); the files stay owned by this user.
    if [ "$(id -u)" -ne 0 ]; then
        log "Setting group 0 on tak/ so the containers can write to it (sudo)..."
        as_root chgrp -R 0 tak
    fi
fi
# Before the database container starts for the first time.
guard_stale_db_lock "tak" || exit 1

# Get version string from version.txt
if [ -f "tak/version.txt" ]; then
    VERSION=$(cat tak/version.txt)
    log "TAK Server version: ${VERSION}"
else
    # Fallback: extract version from ZIP filename
    VERSION=$(basename "$TAK_ZIP" | sed 's/takserver-docker-\(hardened-\)\?//' | sed 's/\.zip//')
    warn "tak/version.txt not found, using filename: ${VERSION}"
fi

#----------------------------------------------------------------------
# 4. Configure CoreConfig.xml
#----------------------------------------------------------------------
step "4: Configure CoreConfig.xml"

DB_PASS=$(openssl rand -hex 12)

if [ ! -f "tak/CoreConfig.xml" ]; then
    if [ -f "tak/CoreConfig.example.xml" ]; then
        cp tak/CoreConfig.example.xml tak/CoreConfig.xml
        log "Copied CoreConfig.example.xml → CoreConfig.xml"
    else
        err "No CoreConfig.example.xml found"
        exit 1
    fi
fi

# Set database password (replace empty or placeholder password)
sed -i "s|password=\"\"|password=\"${DB_PASS}\"|g" tak/CoreConfig.xml

# If there's already a password placeholder like password="YourPasswordHere"
sed -i "s|password=\"YourPasswordHere\"|password=\"${DB_PASS}\"|g" tak/CoreConfig.xml

log "Database password set (it is shown once, in the summary at the end)"
log "CoreConfig.xml ready"

# Certificate enrollment on 8446 (ops #703). Without a <certificateSigning> block in CoreConfig.xml, 8446 answers
# /Marti/api/tls/config with HTTP 500 ("CertificateSigning element not found in CoreConfig!") and an ATAK user who types the
# server address, a username and a password gets no certificate. The 5.8 CoreConfig.example.xml only holds the block as a comment
# (and has no <vbm/> line to hang it on, unlike the .deb), so the block is added before </Configuration>; the elements of
# <Configuration> can be in any order. Also points the truststore at the intermediate CA's, which trusts the root and the
# intermediate, so the certificates the intermediate signs are accepted on 8089.
# BEGIN enable_enrollment (the CI check .github/ci/test_docker_enrollment.sh runs exactly this function)
enable_enrollment() {
    local cfg="$1" ica="$2" org="$3" ou="$4"
    [ -f "$cfg" ] || { err "enable_enrollment: no $cfg"; return 1; }
    if ! grep -q 'tak-server-installer: certificate enrollment' "$cfg"; then
        # keystorePass is the password makeCert.sh gives the signing keystore (CAPASS, default atakatak)
        sed -i "s|</Configuration>|<!-- tak-server-installer: certificate enrollment (8446) -->\\n<certificateSigning CA=\"TAKServer\">\\n<certificateConfig>\\n<nameEntries>\\n<nameEntry name=\"O\" value=\"${org}\"/>\\n<nameEntry name=\"OU\" value=\"${ou}\"/>\\n</nameEntries>\\n</certificateConfig>\\n<TAKServerCAConfig keystore=\"JKS\" keystoreFile=\"/opt/tak/certs/files/${ica}-signing.jks\" keystorePass=\"atakatak\" validityDays=\"3650\" signatureAlg=\"SHA256WithRSA\"/>\\n</certificateSigning>\\n</Configuration>|" "$cfg"
    fi
    sed -i "s|files/truststore-root\\.jks|files/truststore-${ica}.jks|" "$cfg"
}
# END enable_enrollment

#----------------------------------------------------------------------
# 5. Configure cert-metadata.sh
#----------------------------------------------------------------------
step "5: Configure cert-metadata.sh"

CERT_META="tak/certs/cert-metadata.sh"
if [ -f "$CERT_META" ]; then
    sed -i "s|^COUNTRY=.*|COUNTRY=${COUNTRY}|" "$CERT_META"
    sed -i "s|^STATE=.*|STATE=${STATE}|" "$CERT_META"
    sed -i "s|^CITY=.*|CITY=${CITY}|" "$CERT_META"
    sed -i "s|^ORGANIZATION=.*|ORGANIZATION=${ORGANIZATION}|" "$CERT_META"
    sed -i "s|^ORGANIZATIONAL_UNIT=.*|ORGANIZATIONAL_UNIT=${ORGANIZATIONAL_UNIT}|" "$CERT_META"
    log "cert-metadata.sh configured:"
    log "  O=${ORGANIZATION}, OU=${ORGANIZATIONAL_UNIT}"
    log "  L=${CITY}, ST=${STATE}, C=${COUNTRY}"
else
    warn "cert-metadata.sh not found at expected location"
fi

#----------------------------------------------------------------------
# 5b. Database config: no failing WAL archive command (ops #862)
#----------------------------------------------------------------------
# TAK's postgresql.conf archives WAL into a folder that does not exist, so PostgreSQL never recycles its WAL (see the wal_archive block).
# The file is copied into the database at its first start, so it is fixed here, before the database image is built and started.
if wal_conf_patch "tak/db-utils/postgresql.conf" "."; then
    log "Database config: WAL archiving no longer copies into a missing folder (archive_command is ${WAL_NOOP_COMMAND}), so PostgreSQL can recycle its WAL"
fi

#----------------------------------------------------------------------
# 6. Build TAK Server Database Image
#----------------------------------------------------------------------
step "6: Build TAK Server Database Image"

log "Building takserver-db:${VERSION} ..."

# BEGIN db_dockerfile
# Picks the bundle's DB Dockerfile and writes the patched copies the DB image is built from. Used by this script (step 6) and by
# docker/tak-docker-update-db.sh, which rebuilds the DB image on an existing install; the CI check .github/ci/test_docker_update_db.sh
# fails if the two copies differ. Run from the extracted bundle folder (where docker/ and tak/ are). The functions use log, warn, err.
DB_BASE_IMAGE="${DB_BASE_IMAGE-postgres:15-bookworm}"
# >>> pgdg-major (ops #702; tested by .github/ci/test_db_pgdg_repo.sh)
# The 5.8 hardened DB image starts FROM ubi10/ubi:10.2, but its own "dnf update" moves it to the newest RHEL minor
# (10.3 since Nov 2026). PGDG's repo file reads baseurl=.../redhat/rhel-$releasever_major.$releasever_minor-$basearch
# (older ones: rhel-$releasever-$basearch), and PGDG publishes a new minor's folder only some time after Red Hat ships
# it. Until then every PGDG repo 404s and the image build stops at "dnf install ... pgdg-redhat-repo-latest.noarch.rpm".
# This comes back at every RHEL minor. PGDG's rhel-<major> folder carries the same packages as its newest minor, and
# the image is always on the newest minor, so the patched copy adds one RUN after every RUN that installs the
# pgdg-redhat-repo rpm, pointing only the pgdg*.repo baseurls at rhel-<major>. UBI, EPEL and Rocky repos are untouched.
# Same fix as infra-TAK's _patch_tak_db_pgdg_releasever. A Dockerfile without that rpm is built as shipped.
PGDG_MAJOR_MARK='# tak-server-installer: PGDG repos on the EL major path (ops #702)'
read -r -d '' PGDG_MAJOR_STEP <<'PGDG_EOF' || true
RUN for f in /etc/yum.repos.d/pgdg*.repo; do [ -f "$f" ] && sed -i 's|/rhel-\$releasever[_a-z.$]*-\$basearch|/rhel-'"$(rpm -E %rhel)"'-$basearch|g' "$f"; done; true
PGDG_EOF
# Writes a copy of Dockerfile $1 to $2 with the step after each pgdg-redhat-repo RUN. Returns 1 if it added none.
pgdg_major_patch() {
    PGDG_STEP="${PGDG_MAJOR_MARK}"$'\n'"${PGDG_MAJOR_STEP}" awk '
        { print }
        !inrun && /^[[:space:]]*[Rr][Uu][Nn][[:space:]]/ { inrun = 1; blk = "" }
        inrun {
            blk = blk $0 "\n"
            if ($0 !~ /\\[[:space:]]*$/) {
                inrun = 0
                if (blk ~ /pgdg-redhat-repo[^[:space:]"'\'']*\.rpm/) { print ENVIRON["PGDG_STEP"]; n++ }
            }
        }
        END { exit (n ? 0 : 1) }' "$1" > "$2"
}
# <<< pgdg-major

# Sets DB_DOCKERFILE to the bundle's own DB Dockerfile (the first that exists, ARM64 first on ARM). Returns 1 if there is none.
select_db_dockerfile() {
    local df
    DB_DOCKERFILE=""
    ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)

    if [[ "$ARCH" == "arm64" || "$ARCH" == "aarch64" ]]; then
        for df in \
            "docker/Dockerfile.takserver-db-arm" \
            "docker/Dockerfile.takserver-db.arm64" \
            "docker/Dockerfile.hardened-takserver-db" \
            "docker/Dockerfile.takserver-db"; do
            if [ -f "$df" ]; then
                DB_DOCKERFILE="$df"
                break
            fi
        done
    else
        for df in \
            "docker/Dockerfile.hardened-takserver-db" \
            "docker/Dockerfile.takserver-db"; do
            if [ -f "$df" ]; then
                DB_DOCKERFILE="$df"
                break
            fi
        done
    fi

    if [ -z "$DB_DOCKERFILE" ]; then
        err "No database Dockerfile found in docker/"
        ls docker/
        return 1
    fi

    log "Using Dockerfile: ${DB_DOCKERFILE}"
}

# The standard 5.6/5.7 bundles build the DB image FROM postgres:15.1 (Debian bullseye), whose apt repo is retired, so that build fails.
# The base swap and the PGDG fix go into patched copies; the bundle's own Dockerfile is left untouched. Updates DB_DOCKERFILE.
patch_db_dockerfile() {
    # postgres:15 / 15.x / 15[.x]-bullseye no longer build (see DB_BASE_IMAGE above).
    # Build from a patched copy; the bundle's own Dockerfile is left untouched.
    OLD_BASE_RE='^([Ff][Rr][Oo][Mm][[:space:]]+)((docker\.io/)?(library/)?postgres:15(\.[0-9]+)*(-bullseye)?)([[:space:]]|$)'
    if [ -n "$DB_BASE_IMAGE" ] && grep -Eq "$OLD_BASE_RE" "$DB_DOCKERFILE"; then
        OLD_BASE=$(grep -E "$OLD_BASE_RE" "$DB_DOCKERFILE" | head -1 | awk '{print $2}')
        PATCHED_DOCKERFILE="${DB_DOCKERFILE}.patched"
        sed -E "s#${OLD_BASE_RE}#\1${DB_BASE_IMAGE}\7#" "$DB_DOCKERFILE" > "$PATCHED_DOCKERFILE"
        warn "DB image base ${OLD_BASE} no longer builds (retired apt repo); using ${DB_BASE_IMAGE} (same PostgreSQL 15)"
        log "Patched copy: ${PATCHED_DOCKERFILE} (original unchanged)"
        DB_DOCKERFILE="$PATCHED_DOCKERFILE"
    fi

    if ! grep -qF "$PGDG_MAJOR_MARK" "$DB_DOCKERFILE"; then
        PGDG_DOCKERFILE="${DB_DOCKERFILE%.patched}.patched"
        if pgdg_major_patch "$DB_DOCKERFILE" "${PGDG_DOCKERFILE}.tmp"; then
            mv -f "${PGDG_DOCKERFILE}.tmp" "$PGDG_DOCKERFILE"
            warn "PostgreSQL repos in the DB image use the RHEL major version (PGDG has no folder yet for the newest RHEL minor)."
            log "Patched copy: ${PGDG_DOCKERFILE} (original unchanged)"
            DB_DOCKERFILE="$PGDG_DOCKERFILE"
        else
            rm -f "${PGDG_DOCKERFILE}.tmp"
        fi
    fi
}
# END db_dockerfile

select_db_dockerfile || exit 1

# Hardened 5.8 bundles read ARG TARGETARCH, which the legacy builder leaves empty.
if [ "$HAVE_BUILDX" -eq 0 ] && grep -Eq '^[[:space:]]*ARG[[:space:]]+TARGETARCH' "$DB_DOCKERFILE"; then
    err "This TAK Server bundle needs Docker BuildKit (docker buildx) to detect the CPU type, and it is not installed."
    echo "  Ubuntu/Debian: sudo apt-get install docker-buildx"
    echo "  RHEL/Rocky:    sudo dnf install docker-buildx-plugin (Docker's own repo)"
    echo "  Then re-run this script."
    exit 1
fi

patch_db_dockerfile

# --pull --no-cache: build on the newest base image and the newest PostgreSQL packages, never on layers a rebuild kept from an
# earlier install (a PostgreSQL minor release reached new installs only this way, ops #756).
$DOCKER build --pull --no-cache -t takserver-db:"${VERSION}" -f "$DB_DOCKERFILE" .

log "Database image built"

#----------------------------------------------------------------------
# 7. Create Docker Network
#----------------------------------------------------------------------
step "7: Create Docker Network"

NETWORK_NAME="takserver-${VERSION}"

# Remove old network if exists
$DOCKER network rm "$NETWORK_NAME" 2>/dev/null || true
$DOCKER network create "$NETWORK_NAME"

log "Network created: ${NETWORK_NAME}"

#----------------------------------------------------------------------
# 8. Run TAK Server Database Container
#----------------------------------------------------------------------
step "8: Start Database Container"

DB_CONTAINER="takserver-db-${VERSION}"
# TAK Server reaches the DB over the Docker network (tak-database); publish
# 5432 on loopback only so it stays off public interfaces.
DB_PORT="127.0.0.1:5432:5432"

# Stop/remove old container if exists
$DOCKER rm -f "$DB_CONTAINER" 2>/dev/null || true

if [ "$PERSIST_DB" = true ]; then
    DB_DATA_DIR="${INSTALL_DIR}/tak-db-data"
    mkdir -p "$DB_DATA_DIR"
    log "Database persistence: ${DB_DATA_DIR}"
    # The 5.8 hardened database image runs PostgreSQL as a non-root user (postgres:0). PostgreSQL refuses a data
    # directory it does not own, so on a root-owned folder it never starts ("localhost:5432 - no response" forever).
    # Hand the folder to whatever user the image runs as; 5.6/5.7 images run as root and are left alone.
    DB_RUN_UID=$($DOCKER run --rm --entrypoint id takserver-db:"${VERSION}" -u 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$DB_RUN_UID" =~ ^[0-9]+$ ]] && [ "$DB_RUN_UID" != "0" ]; then
        as_root chown "${DB_RUN_UID}:0" "$DB_DATA_DIR"
        as_root chmod 700 "$DB_DATA_DIR"
        log "Database folder owned by uid ${DB_RUN_UID} (the user the database image runs as)"
        # That image also runs initdb while it is built, and an empty bind-mounted folder hides the result
        # ("pg_ctl: directory ... is not a database cluster directory"). Copy the image's cluster in on first use.
        # The folder is now mode 700 for another uid, so a normal user cannot list it: look as root, or an existing
        # database would read as empty and be overwritten.
        if [ -z "$(as_root ls -A "$DB_DATA_DIR" 2>/dev/null)" ]; then
            $DOCKER run --rm --entrypoint sh -v "${DB_DATA_DIR}":/seed:z takserver-db:"${VERSION}" \
                -c 'cp -a /var/lib/postgresql/data/. /seed/' \
                || { err "Could not initialise the database folder ${DB_DATA_DIR}"; exit 1; }
            log "Database folder initialised from the image"
        fi
    fi

    $DOCKER run -d \
        --restart "$RESTART_POLICY" \
        -v "${DB_DATA_DIR}":/var/lib/postgresql/data:z \
        -v "$(pwd)/tak":/opt/tak:z \
        -it \
        -p "$DB_PORT" \
        --network "$NETWORK_NAME" \
        --network-alias tak-database \
        --name "$DB_CONTAINER" \
        takserver-db:"${VERSION}"
else
    $DOCKER run -d \
        --restart "$RESTART_POLICY" \
        -v "$(pwd)/tak":/opt/tak:z \
        -it \
        -p "$DB_PORT" \
        --network "$NETWORK_NAME" \
        --network-alias tak-database \
        --name "$DB_CONTAINER" \
        takserver-db:"${VERSION}"
fi

log "Database container started: ${DB_CONTAINER}"
log "Waiting 15s for database to initialize..."
sleep 15

#----------------------------------------------------------------------
# 9. Build TAK Server Image
#----------------------------------------------------------------------
step "9: Build TAK Server Image"

# Find the right Dockerfile
if [[ "$ARCH" == "arm64" || "$ARCH" == "aarch64" ]]; then
    for df in \
        "docker/Dockerfile.takserver-arm" \
        "docker/Dockerfile.takserver.arm64" \
        "docker/Dockerfile.hardened-takserver" \
        "docker/Dockerfile.takserver"; do
        if [ -f "$df" ]; then
            TAK_DOCKERFILE="$df"
            break
        fi
    done
else
    for df in \
        "docker/Dockerfile.hardened-takserver" \
        "docker/Dockerfile.takserver"; do
        if [ -f "$df" ]; then
            TAK_DOCKERFILE="$df"
            break
        fi
    done
fi

if [ -z "$TAK_DOCKERFILE" ]; then
    err "No TAK Server Dockerfile found in docker/"
    ls docker/
    exit 1
fi

log "Using Dockerfile: ${TAK_DOCKERFILE}"

# BEGIN app_dockerfile
# The 5.8 hardened Dockerfile blocks openssl updates (exclude=openssl*) and then runs a full "microdnf update" from the
# live UBI 10 repo. Once the repo ships a curl that needs a newer openssl than its pinned Temurin base image carries,
# that step fails with "Could not depsolve transaction" (seen Nov 1 and Nov 27, 2026 on RELEASE-75: base 17.0.19_10 has
# openssl-libs 3.5.5, the repo wants >= 3.5.9). A newer base tag only helps until the next openssl bump, so the retry does
# not move the base: it writes a patched copy where that update runs with --nobest (microdnf then keeps the packages it
# cannot update, here curl, and TAK's openssl pin stays as TAK meant it). infra-TAK ships the same fix. The bundle's own
# Dockerfile is never edited, and the retry runs only after the bundle's own Dockerfile failed with that error.
# Set TAK_BASE_DEPLOY_TAG to force a base tag on the first try (no retry then). Tested by .github/ci/test_docker_app_dockerfile.sh.
# Writes a copy of Dockerfile $1 to $2 with --nobest on each "RUN microdnf update -y" line. Returns 1 if it changed none.
patch_app_dockerfile() {
    sed -E '/--nobest/!s/^([Rr][Uu][Nn][[:space:]]+microdnf[[:space:]]+update[[:space:]]+-y)/\1 --nobest/' "$1" > "$2" || return 1
    ! cmp -s "$1" "$2"
}
# Builds the TAK Server app image (takserver:$VERSION) from Dockerfile $1 in the current folder. Returns 1 if it cannot.
build_app_image() {
    local df="$1" build_log build_args=() patched="$1.patched"
    build_log=$(mktemp)
    if [ -n "${TAK_BASE_DEPLOY_TAG:-}" ] && grep -Eq '^ARG[[:space:]]+BASE_DEPLOY_TAG' "$df"; then
        log "Using base image tag from TAK_BASE_DEPLOY_TAG: ${TAK_BASE_DEPLOY_TAG}"
        build_args=(--build-arg "BASE_DEPLOY_TAG=${TAK_BASE_DEPLOY_TAG}")
    fi
    set -o pipefail   # so a failed build is not hidden by tee
    if $DOCKER build "${build_args[@]}" -t takserver:"${VERSION}" -f "$df" . 2>&1 | tee "$build_log"; then
        set +o pipefail; rm -f "$build_log"; return 0
    fi
    set +o pipefail
    if [ ${#build_args[@]} -eq 0 ] \
        && grep -q 'Could not depsolve transaction' "$build_log" \
        && grep -q 'openssl' "$build_log" \
        && patch_app_dockerfile "$df" "$patched"; then
        rm -f "$build_log"
        warn "The bundle's base image can no longer take the current UBI 10 updates (its openssl is older than the repo's curl needs)."
        warn "Retrying once with 'microdnf update --nobest' (packages that cannot be updated stay as they are)."
        log "Patched copy: ${patched} (original unchanged)"
        $DOCKER build -t takserver:"${VERSION}" -f "$patched" . \
            || { err "TAK Server image build failed again with the patched copy ${patched}."; return 1; }
        return 0
    fi
    rm -f "$build_log" "$patched"
    return 1
}
# END app_dockerfile

build_app_image "$TAK_DOCKERFILE" || exit 1

log "TAK Server image built"

#----------------------------------------------------------------------
# 10. Run TAK Server Container
#----------------------------------------------------------------------
step "10: Start TAK Server Container"

TAK_CONTAINER="takserver-${VERSION}"

# Stop/remove old container if exists
$DOCKER rm -f "$TAK_CONTAINER" 2>/dev/null || true

# The 5.8 hardened image has a HEALTHCHECK (tak/health/takserver/health_check.sh) that logs in to 8443 with
# /opt/tak/certs/files/$ADMIN_CERT_NAME.p12 using $ADMIN_CERT_PASS. Without these two variables it can never succeed and
# `docker ps` shows "unhealthy" although the server works. The older images have no health check and ignore them.
#
# Published ports: 8089, 8443 and 8446 are what clients and admins use. Docker skips ufw/firewalld for published ports,
# so everything else is published on loopback only, and tak-docker-firewall.sh (below) drops the rest.
if [ "$FEDERATION_PORTS" = true ]; then
    FED_BIND="0.0.0.0"
    OPEN_PORTS=(8089 8443 8446 8444 9000 9001)
else
    FED_BIND="127.0.0.1"
    OPEN_PORTS=(8089 8443 8446)
fi
$DOCKER run -d \
    --restart "$RESTART_POLICY" \
    -v "$(pwd)/tak":/opt/tak:z \
    -e ADMIN_CERT_NAME="$ADMIN_CERT" \
    -e ADMIN_CERT_PASS="$CERT_PASS" \
    -it \
    -p 8089:8089 \
    -p 8443:8443 \
    -p 8446:8446 \
    -p "${FED_BIND}:8444:8444" \
    -p "${FED_BIND}:9000:9000" \
    -p "${FED_BIND}:9001:9001" \
    --network "$NETWORK_NAME" \
    --name "$TAK_CONTAINER" \
    takserver:"${VERSION}"

log "TAK Server container started: ${TAK_CONTAINER}"

# Second line of defence: only the ports above may take new connections from outside, however Docker publishes them.
FW_SCRIPT="${SCRIPT_DIR}/tak-docker-firewall.sh"
FW_OK=false
if [ -f "$FW_SCRIPT" ] && command -v iptables &>/dev/null; then
    if sudo bash "$FW_SCRIPT" persist "${OPEN_PORTS[@]}"; then
        FW_OK=true
        log "Firewall rules for published ports installed (open: ${OPEN_PORTS[*]})"
        # Read-only report: the chain is first in DOCKER-USER for IPv4 (and IPv6 where Docker has that chain). A FAIL is a warning, not a stop.
        if ! sudo bash "$FW_SCRIPT" check "${OPEN_PORTS[@]}"; then
            warn "The firewall check found a problem (see above). Re-run it later: sudo bash ${FW_SCRIPT} check ${OPEN_PORTS[*]}"
        fi
    fi
fi
if [ "$FW_OK" != true ]; then
    warn "Could not install the firewall rules for published ports (need iptables, systemd and ${FW_SCRIPT})."
    warn "The optional ports are still bound to this machine only. Re-run later: sudo bash ${FW_SCRIPT} persist ${OPEN_PORTS[*]}"
fi

log "Waiting 30s for TAK Server to initialize..."
sleep 30

# Verify containers are running
if ! $DOCKER ps | grep -q "$TAK_CONTAINER"; then
    err "TAK Server container is not running!"
    echo "Check logs with: docker logs ${TAK_CONTAINER}"
    exit 1
fi

if ! $DOCKER ps | grep -q "$DB_CONTAINER"; then
    err "Database container is not running!"
    echo "Check logs with: docker logs ${DB_CONTAINER}"
    exit 1
fi

log "Both containers running"

# BEGIN prune_health_list
# The 5.8 hardened health checks also checksum a list of files (tak/health/<name>/critical_file_list.txt) and fail
# when one is missing. That list names /usr/share/crypto-policies/back-ends/*/openssl.config, which the current
# UBI 10 crypto-policies package no longer ships, so both containers stay "unhealthy" although they work.
# Drop entries that do not exist inside the container; the rest are still checked. Older bundles have no list.
# Arguments: CONTAINER NAME [TAK_FOLDER, default tak]. When this user cannot write the list (an install made by root),
# the changes go through as_root. The same function is in docker/tak-docker-enable-enrollment.sh, for installs made
# before v1.0.2 (the CI check test_docker_non_root.sh fails if the two copies differ). (From tranzmatt, PR #30.)
prune_health_list() {
    local container="$1" list="${3:-tak}/health/$2/critical_file_list.txt" kept removed=0 line root=""
    [ -f "$list" ] || return 0
    kept=$(mktemp)
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|'#'*) echo "$line" >> "$kept"; continue ;;
        esac
        if $DOCKER exec "$container" test -e "$line" 2>/dev/null; then
            echo "$line" >> "$kept"
        else
            removed=$((removed + 1))
        fi
    done < "$list"
    if [ "$removed" -gt 0 ]; then
        { [ -w "$list" ] && [ -w "$(dirname "$list")" ]; } || root="as_root"
        $root cp "$list" "${list}.orig"
        $root tee "$list" < "$kept" > /dev/null
        $root rm -f "$(dirname "$list")/critical_file_checksums.txt"
        warn "Health check: removed ${removed} file(s) missing from ${container} from $list (original kept as ${list}.orig)"
    fi
    rm -f "$kept"
}
# END prune_health_list
prune_health_list "$DB_CONTAINER" takserver-db
prune_health_list "$TAK_CONTAINER" takserver

# BEGIN lock_key_files
# Certificate file permissions (ops #832, ops #838). makeCert.sh writes every keystore (the CA signing keystores, admin.p12, user.p12,
# takserver.jks and the others) with mode 644, and TAK Server needs them only to sign certificates (8446), to serve TLS and for its
# health check. They and the CA private keys (<CA>.key, ca-do-not-share.key, root-ca-do-not-share.key) get group 0 and mode 640: the
# owner and group 0 read them, nobody else. Group 0 is what the 5.8 hardened container's user (tak, uid 1001) is in, and on the
# host it is root only. The truststores hold no private key and are copied to phones, so they are not changed (a name with
# "truststore" in it). A link is never followed. Safe to run again. Argument: CONTAINER.
# Afterwards the container's own user must still be able to open every keystore, or sign-in on 8446 or the health check would
# stop: returns 1 if not.
# The same function is in docker/tak-docker-enable-enrollment.sh, for installs made before this (the CI check
# .github/ci/test_ca_key_modes.sh runs it and fails if the two copies differ). Needs $DOCKER, log, warn and err.
lock_key_files() {
    local container="$1" changed
    changed=$($DOCKER exec -u root "$container" bash -c '
        cd /opt/tak/certs/files || exit 2
        n=0
        lock() {
            { [ -f "$1" ] && [ ! -L "$1" ]; } || return 0
            [ "$(stat -c %g:%a "$1")" = "0:640" ] && return 0
            chgrp -h 0 "$1" && chmod 640 "$1" || exit 1
            n=$((n + 1))
        }
        for f in *.jks *.p12; do
            case "$f" in *truststore*) continue ;; esac
            lock "$f"
            case "$f" in *-signing.*) lock "${f%-signing.*}.key" ;; esac
        done
        lock ca-do-not-share.key
        lock root-ca-do-not-share.key
        echo "$n"') || { warn "Could not set group 0 and mode 640 on the keystores and CA keys in /opt/tak/certs/files in $container."; return 1; }
    $DOCKER exec "$container" bash -c 'for f in /opt/tak/certs/files/*.jks /opt/tak/certs/files/*.p12; do case "${f##*/}" in *truststore*) continue ;; esac; [ ! -e "$f" ] || [ -L "$f" ] || [ -r "$f" ] || exit 1; done' \
        || { err "TAK Server's own user cannot read a keystore in /opt/tak/certs/files in $container. TAK Server (sign-in on 8446, TLS) and its health check need them."; return 1; }
    [ "${changed:-0}" = "0" ] || log "Keystores and CA keys: group 0, mode 640 (${changed} file(s) changed). Only the owner and group 0 can read them."
}
# END lock_key_files

#----------------------------------------------------------------------
# 11. Generate Certificates
#----------------------------------------------------------------------
step "11: Generate Certificates"

log "Generating Root CA: ${CA_NAME}"
$DOCKER exec $EXEC_TTY "$TAK_CONTAINER" bash -c \
    "cd /opt/tak/certs && ./makeRootCa.sh --ca-name ${CA_NAME}"

# An intermediate CA, like the Ubuntu installer makes. TAK Server signs the certificates it hands out on 8446 with its keystore
# (${INTERMEDIATE_CA_NAME}-signing.jks). MOVE_CA=true and the "y" answer make later certificates (server, admin) signed by it too.
log "Generating intermediate (signing) CA: ${INTERMEDIATE_CA_NAME}"
$DOCKER exec $EXEC_TTY "$TAK_CONTAINER" bash -c \
    "cd /opt/tak/certs && echo y | MOVE_CA=true ./makeCert.sh ca ${INTERMEDIATE_CA_NAME}"
[ -s "tak/certs/files/${INTERMEDIATE_CA_NAME}-signing.jks" ] || { err "No signing keystore was made for ${INTERMEDIATE_CA_NAME}"; exit 1; }
# the CA keystores exist from here on: close the keystores made so far now, and all of them once more in step 13 when the folder has its final owner
lock_key_files "$TAK_CONTAINER" > /dev/null || true

# The server certificate names takserver plus the address and names from step 2b (ops #789): ATAK refuses a certificate that does not
# name the address its user typed.
log "Generating server certificate: ${CERT_NAMES_SHOWN}"
make_server_cert "$TAK_CONTAINER" "$CERT_NAMES" || exit 1

log "Generating admin certificate: ${ADMIN_CERT}"
$DOCKER exec $EXEC_TTY "$TAK_CONTAINER" bash -c \
    "cd /opt/tak/certs && ./makeCert.sh client ${ADMIN_CERT}"

# Edit CoreConfig.xml only while TAK Server is stopped: a running TAK Server writes its own copy of the file over an edit made
# during its first start, and 8446 then answers HTTP 500 (ops #3054).
log "Stopping TAK Server to change CoreConfig.xml..."
$DOCKER stop "$TAK_CONTAINER" > /dev/null
log "Enabling certificate enrollment on 8446"
enable_enrollment tak/CoreConfig.xml "$INTERMEDIATE_CA_NAME" "$ORGANIZATION" "$ORGANIZATIONAL_UNIT" || { $DOCKER start "$TAK_CONTAINER" > /dev/null; exit 1; }

# Start the whole container, do not run `configureInDocker.sh` inside it (ops #703). That script stops the running TAK processes with
# `ps | grep | kill`, and the 5.8 hardened image has no `ps`, so it killed nothing and started a second full set of Java processes
# beside the first. The first set (started before any certificate existed) kept the old CoreConfig.xml and the old truststore, so
# 8446 answered HTTP 500 on some runs and 8089 refused the certificates TAK signs on others. The container's own start command
# (configureInDocker.sh init) starts one clean set that reads the new files.
log "Starting TAK Server with the certificates..."
$DOCKER start "$TAK_CONTAINER" > /dev/null

log "Waiting 45s for TAK Server to restart with certs..."
sleep 45

#----------------------------------------------------------------------
# 12. Create Admin User
#----------------------------------------------------------------------
step "12: Create Admin User"

# BEGIN promote_admin
# Give the admin certificate the administrator role (ops #3085). `certmod -A` needs TAK Server's Ignite layer, and 45 s after the
# start is not always enough (Ubuntu 22.04 ARM64, TAK Server 5.9: certmod failed, the old script threw the error away and still
# printed "Admin certificate authorized"; the customer's admin certificate then got HTTP 403 on 8443 while clients still worked).
# So: run certmod, then read UserAuthenticationFile.xml back for ROLE_ADMIN (bash only: the hardened image may have no grep), and
# try again until both hold. Returns 1 and prints the last certmod output if it never works. Arguments: CONTAINER CERT_NAME.
# TAK_ADMIN_TRIES and TAK_ADMIN_WAIT (seconds) are for tests. Needs $DOCKER, warn and err.
promote_admin() {
    local container="$1" cert="$2" tries="${TAK_ADMIN_TRIES:-20}" wait="${TAK_ADMIN_WAIT:-15}" i out="" rc=""
    for ((i = 1; i <= tries; i++)); do
        out=$($DOCKER exec "$container" bash -c \
            "cd /opt/tak/ && java -jar utils/UserManager.jar certmod -A certs/files/${cert}.pem" 2>&1)
        rc=$?
        # shellcheck disable=SC2016 # single quotes on purpose: the container's bash reads the file, not this one
        if $DOCKER exec "$container" bash -c '[[ "$(</opt/tak/UserAuthenticationFile.xml)" == *ROLE_ADMIN* ]]' > /dev/null 2>&1; then
            [ "$rc" -eq 0 ] || warn "certmod answered non-zero, but the administrator role is in UserAuthenticationFile.xml (it was set before)"
            return 0
        fi
        [ "$i" -lt "$tries" ] || break
        warn "Admin role not set yet (try ${i} of ${tries}, TAK Server may still be starting). Trying again in ${wait}s..."
        sleep "$wait"
    done
    err "The administrator role was not set for ${cert}.pem after ${tries} tries. Last certmod output (exit ${rc:-?}):"
    printf '%s\n' "$out" | tail -n 8 >&2
    return 1
}
# END promote_admin

ADMIN_PROMOTED=false
if promote_admin "$TAK_CONTAINER" "$ADMIN_CERT"; then
    ADMIN_PROMOTED=true
    log "Admin certificate authorized (ROLE_ADMIN is in UserAuthenticationFile.xml)"
else
    err "The ${ADMIN_CERT} certificate has no administrator role, so it cannot open the admin pages on 8443."
    err "When TAK Server is up, run: docker exec ${TAK_CONTAINER} bash -c 'cd /opt/tak && java -jar utils/UserManager.jar certmod -A certs/files/${ADMIN_CERT}.pem'"
fi

#----------------------------------------------------------------------
# 13. Fix File Permissions
#----------------------------------------------------------------------
step "13: Fix File Permissions"

# Hand the cert files to the host user so they can be copied off the box, but keep group 0: the 5.8 hardened
# container runs as tak (uid 1001) in group 0 and must still write here to make more certs (makeCert.sh).
# Group write goes on the folder only. The private keys get group read (mode 640), because makeCert.sh in that container
# must read the CA key to sign a certificate (with the owner-only mode it fails with "Permission denied" and still exits 0).
# Group 0 on the host is root only, so no other host user can read the keys. (ops #753)
CERT_UID=$(id -u)
# Started with sudo: hand the files to the user who typed sudo, not to a guessed uid 1000 (ops #2487)
[ "$CERT_UID" -eq 0 ] && CERT_UID=${SUDO_UID:-0}
[ "$CERT_UID" -eq 0 ] && CERT_UID=1000
$DOCKER exec -u root "$TAK_CONTAINER" bash -c \
    "chown -R ${CERT_UID}:0 /opt/tak/certs/files/ && chmod g+rwx /opt/tak/certs/files/ && find /opt/tak/certs/files -maxdepth 1 -name '*.key' -exec chmod g+r {} +"

log "File permissions fixed (${CERT_UID}:0)"

# Every keystore with a private key (CA signing keystores, admin.p12, user.p12, takserver.jks) and the CA keys: owner and group 0 only
# (see lock_key_files above). To copy admin.p12 off the box use sudo (or root): the host user that owns it can read it too.
if lock_key_files "$TAK_CONTAINER"; then
    log "Keystores and CA keys (admin.p12, user.p12, takserver.jks, CA signing keystores): readable by their owner and group 0 only"
else
    warn "Check the keystores: docker exec -u root ${TAK_CONTAINER} ls -l /opt/tak/certs/files"
fi

#----------------------------------------------------------------------
# 14. Verify
#----------------------------------------------------------------------
step "14: Verify Installation"

echo ""
log "Containers:"
$DOCKER ps --format "  {{.Names}}\t{{.Status}}\t{{.Ports}}" | grep -i tak || true
echo ""

log "Certificate files:"
$DOCKER exec "$TAK_CONTAINER" ls -la /opt/tak/certs/files/ 2>/dev/null | head -20

echo ""
log "Checking TAK Server logs for startup status..."
$DOCKER exec "$TAK_CONTAINER" bash -c \
    "tail -5 /opt/tak/logs/takserver-messaging.log 2>/dev/null" || true

#----------------------------------------------------------------------
# Summary
#----------------------------------------------------------------------
echo ""
if [ "$ADMIN_PROMOTED" = true ]; then
    echo -e "${GRN}================================================${NC}"
    echo -e "${GRN}  TAK Server Installation Complete${NC}"
    echo -e "${GRN}================================================${NC}"
else
    # Not "Complete": the install works for clients, but the admin certificate cannot open the admin pages (ops #3085)
    echo -e "${RED}================================================${NC}"
    echo -e "${RED}  TAK Server installed, but the admin certificate${NC}"
    echo -e "${RED}  has NO administrator role (see step 12 above)${NC}"
    echo -e "${RED}================================================${NC}"
    echo "  Clients and enrollment work. The admin pages on 8443 answer HTTP 403 until you run:"
    echo "    docker exec ${TAK_CONTAINER} bash -c 'cd /opt/tak && java -jar utils/UserManager.jar certmod -A certs/files/${ADMIN_CERT}.pem'"
fi
echo ""
echo -e "  Admin Web UI:  ${YEL}https://${SERVER_IP}:8443${NC}"
echo -e "  Setup Wizard:  ${YEL}https://${SERVER_IP}:8443/setup/${NC}"
echo -e "  TLS Input:     ${YEL}Port 8089${NC}"
echo ""
echo "  Open to the network: ${OPEN_PORTS[*]}"
if [ "$FEDERATION_PORTS" = true ]; then
    echo "    (8444, 9000 and 9001 are federation ports, open because FEDERATION_PORTS=true)"
else
    echo "  Federation ports 8444, 9000 and 9001: this machine only."
    echo "    To use federation, set FEDERATION_PORTS=true at the top of this script and run it again."
fi
if [ "$FW_OK" = true ]; then
    echo "  Docker bypasses ufw, so a rule set (tak-docker-firewall.service) drops new connections to any other published port (IPv4, and IPv6 where Docker has its own rules)."
    echo "    Check it any time: sudo bash ${FW_SCRIPT} check ${OPEN_PORTS[*]}"
else
    echo -e "  ${YEL}The Docker firewall rules were NOT installed (see the warning above).${NC}"
fi
echo ""
echo -e "  ${RED}--- CREDENTIALS (SAVE THESE) ---${NC}"
echo -e "  DB Password:   ${YEL}${DB_PASS}${NC}"
echo -e "  Cert Password: ${YEL}${CERT_PASS}${NC}"
echo -e "  ${RED}--------------------------------${NC}"
echo ""
echo "  Certificate files: $(pwd)/tak/certs/files/"
echo ""
echo "  To access the Web UI:"
echo "    1. Copy ${ADMIN_CERT}.p12 to your workstation"
echo "    2. Import into browser (password: ${CERT_PASS})"
echo "    3. Browse to https://${SERVER_IP}:8443"
echo "    4. Select the ${ADMIN_CERT} certificate when prompted"
echo ""
echo "  To sign in from ATAK with a username and password (port 8446):"
echo "    1. Add a user in the web UI, or with UserManager."
echo "    2. Give ATAK this CA file (password: ${CERT_PASS}), or it says: self-signed certificate in certificate chain:"
echo "         $(pwd)/tak/certs/files/truststore-${INTERMEDIATE_CA_NAME}.p12"
echo "       The easiest way for many phones is a data package. DEPLOYMENT-GUIDE.md, 'Signing in from ATAK', has the steps."
echo "    3. In ATAK, type one of these as the server address: ${CERT_NAMES_SHOWN}"
echo "       Any other address ends in: The TAK Server's identity could not be verified."
echo "       To add one later, run docker/tak-docker-enable-enrollment.sh --server-name NAME."
echo ""
echo "  Docker commands (run from $(pwd)):"
echo "    Logs:    docker logs -f ${TAK_CONTAINER}"
echo "    DB Logs: docker logs -f ${DB_CONTAINER}"
echo "    Stop:    ${SCRIPT_DIR}/tak-docker-stop.sh   (shuts PostgreSQL down cleanly; a plain docker stop of ${DB_CONTAINER} kills it)"
echo "    Start:   docker start ${DB_CONTAINER} ${TAK_CONTAINER}"
echo "    Shell:   docker exec -it ${TAK_CONTAINER} bash"
echo "    Restart: docker restart ${TAK_CONTAINER}"
echo ""
echo "  Optional Compose (from repo clone, after images are built):"
echo "    export VERSION=\"${VERSION}\""
echo "    cp /path/to/tak-server-installer/docker/docker-compose.yml ."
echo "    docker compose up -d"
echo ""
echo -e "  ${YEL}NOTE: The 'tak' directory is shared between host and containers.${NC}"
echo -e "  ${YEL}You can edit CoreConfig.xml and view logs directly from the host.${NC}"
echo ""

# A missing administrator role is a failed install: the harness and any wrapper must see it (ops #3085)
[ "$ADMIN_PROMOTED" = true ] || exit 1
