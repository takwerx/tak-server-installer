#!/bin/bash
#==========================================================================
# Give an existing TAK Server Docker install the newest PostgreSQL build, with a backup first and a way back.
#
# Why: the installer builds the TAK Server database image once, at install time. PostgreSQL minor releases (bug and
# security fixes) reach new installs only. An install that already exists keeps the image it built earlier, and running the
# installer again stops at the existing database container on purpose (a re-run would delete the data). This script rebuilds the
# image, checks that it really carries a newer PostgreSQL, and swaps the database container onto it. The data stays where it is.
#
# What it does:
#   0. makes PostgreSQL start again after a reboot (a stale lock file in the database container stopped it): it adds one line to
#      tak/db-utils/configureInDocker.sh, and if PostgreSQL is down now, restarts the database and TAK Server. This happens even when
#      there is no newer PostgreSQL.
#   1. rebuilds the database image from the bundle's own Dockerfile with --pull --no-cache (same patches as the installer), under a
#      temporary name. Nothing on the running install changes during the build (it takes a few minutes).
#   2. stops there if the new image has the same PostgreSQL version as the running database ("Already up to date"), unless --force.
#   3. writes a full backup (pg_dumpall) next to the tak folder and notes the table counts.
#   4. stops TAK Server and the database (a couple of minutes without service), keeps the old database container (restart policy "no")
#      and image under new names, starts a database container from the new image on the same data, and starts TAK Server again.
#   5. checks that the database runs the new version, has the same tables and rows, and that TAK Server is connected to it.
#      If any of that fails, it puts the old container and image back and starts them, then tells you.
#
# Run it on the machine that runs the containers, from a copy of this repo:   ./docker/tak-docker-update-db.sh
#   --yes              do not ask before stopping TAK Server
#   --force            swap even when the new image has the same PostgreSQL version
#   --container NAME   the TAK Server container (only needed when there is more than one)
#   --db-loopback      move the database port (5432) to this machine only, without asking
#   --keep-db-port     keep the database port as it is, without asking (a second server reaches the database over the network)
# An install made before the loopback fix publishes 5432 on every network interface. The script says so and asks whether to
# move it to 127.0.0.1 (the default is yes). With --yes and neither option it changes nothing about the port and warns.
# Needs the extracted TAK Server bundle folder the installer used (the one with docker/ and tak/ in it). The database data must live in
# the tak-db-data folder (hardened 5.8 bundles, or PERSIST_DB=true) or a Docker volume. Standard 5.6/5.7 bundles keep the data inside the
# container: the script stops for those and changes nothing. Compose installs are not changed either (see DEPLOYMENT-GUIDE.md).
#==========================================================================

RED='\033[0;31m'
GRN='\033[0;32m'
YEL='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GRN}[+]${NC} $1"; }
warn() { echo -e "${YEL}[!]${NC} $1"; }
err()  { echo -e "${RED}[ERROR]${NC} $1" >&2; }

# Copies (as_root and stale_db_lock are copied from tak-docker-install.sh, stuck_db is in tak-docker-enable-enrollment.sh too; the CI
# check .github/ci/test_docker_stale_lock.sh fails if the copies differ)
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
# BEGIN stuck_db
# A database container can be "Up" while PostgreSQL inside it is not (ops #2964): restart it, then TAK Server, which could not
# connect. Run after guard_stale_db_lock, or the restart finds the same lock file. Arguments: DB_CONTAINER TAK_CONTAINER.
restart_stuck_db() {
    local db="$1" tak="$2" rc waited=0 step="${STUCK_DB_POLL_SECONDS:-5}"
    [ "$($DOCKER inspect -f '{{.State.Running}}' "$db" 2>/dev/null)" = "true" ] || return 0
    # pg_isready: 0 = answers, 1 = starting or recovering, 2 = no answer. Only "no answer" for a minute counts as stuck.
    while :; do
        rc=0; $DOCKER exec -u postgres "$db" pg_isready -q -h localhost > /dev/null 2>&1 || rc=$?
        [ "$rc" -eq 2 ] || return 0
        [ "$waited" -lt 12 ] || break
        sleep "$step"; waited=$((waited + 1))
    done
    warn "PostgreSQL does not run in $db. Restarting it, then TAK Server."
    $DOCKER restart "$db" > /dev/null || { err "Could not restart $db. Look at: docker logs $db"; return 1; }
    waited=0
    while ! $DOCKER exec -u postgres "$db" pg_isready -q -h localhost > /dev/null 2>&1; do
        [ "$waited" -lt 36 ] || { err "PostgreSQL still does not answer in $db. Look at: docker logs $db and the PostgreSQL log in the database folder."; return 1; }
        sleep "$step"; waited=$((waited + 1))
    done
    log "PostgreSQL answers again."
    if [ "$($DOCKER inspect -f '{{.State.Running}}' "$tak" 2>/dev/null)" = "true" ]; then
        $DOCKER restart "$tak" > /dev/null || warn "Could not restart $tak. Do it by hand: docker restart $tak"
    fi
    return 0
}
# END stuck_db

# Copy of the block in tak-docker-install.sh: both scripts must prepare the DB Dockerfile the same way (the CI check
# .github/ci/test_docker_update_db.sh fails if the two copies differ).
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

# The PostgreSQL version of an image, such as 15.20 or 18.7. Prints nothing when it cannot tell.
pg_image_version() {
    $DOCKER run --rm --entrypoint sh "$1" -c 'postgres --version 2>/dev/null || pg_config --version 2>/dev/null' 2>/dev/null \
        | grep -oE '[0-9]+\.[0-9]+' | head -1
}

# The PostgreSQL version a running database container reports, such as 15.19 or 18.6.
pg_running_version() {
    $DOCKER exec -u postgres "$1" psql -d cot -tAc 'show server_version' 2>/dev/null | grep -oE '^[0-9]+(\.[0-9]+)?' | head -1
}

# 0 when version $1 is lower than version $2.
version_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

# How many tables the public schema holds. Compared before and after the swap, next to the exact row count of cot_router.
db_tables() {
    $DOCKER exec -u postgres "$1" psql -d cot -tAc "select count(*) from pg_class where relkind = 'r' and relnamespace = 'public'::regnamespace" 2>/dev/null | tr -d '[:space:]'
}

# The exact row count of cot_router (TAK's main table), where the table exists.
cot_count() {
    $DOCKER exec -u postgres "$1" psql -d cot -tAc 'select count(*) from cot_router' 2>/dev/null | tr -d '[:space:]'
}

# Waits until the database container $1 answers a query. $2 = seconds to wait.
wait_for_db() {
    local c="$1" max="${2:-180}" waited=0
    while [ "$waited" -lt "$max" ]; do
        if [ "$($DOCKER exec -u postgres "$c" psql -d cot -tAc 'select 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
            return 0
        fi
        sleep "${UPDATE_POLL_SECONDS:-5}"
        waited=$((waited + ${UPDATE_POLL_SECONDS:-5}))
        [ "${UPDATE_POLL_SECONDS:-5}" -eq 0 ] && waited=$((waited + 1))
    done
    return 1
}

# Waits until TAK Server holds a connection to the database ("martiuser"). It opens them a minute or two after it starts.
wait_for_tak_connection() {
    local c="$1" max="${2:-300}" waited=0 n
    while [ "$waited" -lt "$max" ]; do
        n=$($DOCKER exec -u postgres "$c" psql -d cot -tAc "select count(*) from pg_stat_activity where usename = 'martiuser'" 2>/dev/null | tr -d '[:space:]')
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]; then
            return 0
        fi
        sleep "${UPDATE_POLL_SECONDS:-5}"
        waited=$((waited + ${UPDATE_POLL_SECONDS:-5}))
        [ "${UPDATE_POLL_SECONDS:-5}" -eq 0 ] && waited=$((waited + 1))
    done
    return 1
}

# Stops a database container cleanly. The TAK Server database image ends its entrypoint in "tail -f /dev/null" as PID 1, which ignores
# SIGTERM: "docker stop" alone waits out its whole timeout and then kills PostgreSQL, which has to run crash recovery at its next start
# ("database system was not properly shut down"; seen Nov 14, 2026 on a 5.8 hardened install). So PostgreSQL is shut down first (fast mode
# writes a checkpoint and closes every session), then the container is stopped. Arguments: CONTAINER DATA_DIR.
stop_db() {
    $DOCKER exec -u postgres "$1" pg_ctl -D "$2" stop -m fast -w > /dev/null 2>&1 \
        || $DOCKER exec -u postgres "$1" psql -d cot -tAc 'checkpoint' > /dev/null 2>&1 || true
    $DOCKER stop -t 15 "$1" > /dev/null
}

# Puts the old database container and image back and starts both containers.
# Arguments: DB TAK OLD_CONTAINER IMAGE_TAG OLD_IMAGE_TAG OLD_RESTART_POLICY.
roll_back() {
    local db="$1" tak="$2" old="$3" tag="$4" oldtag="$5" policy="$6"
    warn "Putting the old database back."
    $DOCKER rmi "${tag}-new" > /dev/null 2>&1 || true
    $DOCKER rm -f "$db" > /dev/null 2>&1 || true
    $DOCKER rename "$old" "$db" || { err "Could not rename $old back to $db. Do it by hand: docker rename $old $db && docker update --restart $policy $db"; return 1; }
    $DOCKER update --restart "$policy" "$db" > /dev/null 2>&1 || warn "Could not set the restart policy of $db. Do it by hand: docker update --restart $policy $db"
    $DOCKER tag "$oldtag" "$tag" && $DOCKER rmi "$oldtag" > /dev/null 2>&1
    $DOCKER start "$db" > /dev/null || { err "The old database container did not start: docker logs $db"; return 1; }
    if wait_for_db "$db" 180; then
        $DOCKER start "$tak" > /dev/null || true
        err "The old database is back and TAK Server is starting. Nothing was lost (the backup file is kept too)."
    else
        err "The old database container is back but does not answer yet. Look at: docker logs $db"
    fi
    return 0
}

# Docker takes the network away from a container whose start failed because its port was taken, and later starts do not bring
# it back (ops #3084). Prints the command that does, or nothing when the container still has its network.
db_network_connect() {
    [ -z "$($DOCKER inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$1" 2>/dev/null)" ] || return 0
    local net
    net=$($DOCKER inspect -f '{{.HostConfig.NetworkMode}}' "$1" 2>/dev/null)
    case "$net" in ''|default|bridge|host|none|container:*) return 0 ;; esac
    echo "docker network connect --alias tak-database $net $1"
}

# >>> db-port-loopback (ops #2487; tested by .github/ci/test_docker_update_db.sh)
# The database port rule of an old install is copied to the new container. PORTS is one "HostIp:HostPort:ContainerPort/proto" per line
# (an empty HostIp means every interface). db_port_exposed prints the lines for container port 5432 whose HostIp is not loopback.
db_port_exposed() {
    local line cport rest hport ip
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        cport=${line##*:}; rest=${line%:*}
        case "$cport" in 5432|5432/*) ;; *) continue ;; esac
        case "$rest" in *:*) hport=${rest##*:}; ip=${rest%:*} ;; *) hport=$rest; ip="" ;; esac
        case "$ip" in 127.*|::1|"[::1]"|localhost) continue ;; esac
        echo "$line"
    done <<< "$1"
}
# Rewrites those lines to 127.0.0.1 and leaves every other line as it was.
db_port_to_loopback() {
    local line cport rest hport
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        if [ -n "$(db_port_exposed "$line")" ]; then
            cport=${line##*:}; rest=${line%:*}; hport=${rest##*:}
            echo "127.0.0.1:${hport}:${cport}"
        else
            echo "$line"
        fi
    done <<< "$1"
}
# <<< db-port-loopback

main() {
    local ASSUME_YES=false FORCE=false CONTAINER="" DOCKER DB_PORT_MODE=ask
    while [ $# -gt 0 ]; do
        case "$1" in
            --yes|-y) ASSUME_YES=true ;;
            --force) FORCE=true ;;
            --db-loopback) DB_PORT_MODE=loopback ;;
            --keep-db-port) DB_PORT_MODE=keep ;;
            --container) CONTAINER="${2:-}"; shift ;;
            -h|--help) sed -n 2,35p "$0"; return 0 ;;
            *) err "Unknown option: $1 (see --help)"; return 2 ;;
        esac
        shift
    done

    command -v docker &>/dev/null || { err "Docker is not installed on this machine. Run this on the machine that runs TAK Server."; return 1; }
    if docker info &>/dev/null; then DOCKER="docker"; else DOCKER="sudo docker"; fi

    # --- find the TAK Server container and its database container
    if [ -z "$CONTAINER" ]; then
        local names count
        names=$($DOCKER ps -a --format '{{.Names}}' | grep -E '^takserver-[0-9]' || true)
        count=$(printf '%s' "$names" | grep -c . || true)
        if [ "$count" -eq 0 ]; then
            err "No TAK Server container found (a name like takserver-5.8-RELEASE-75). Is this the machine that runs it?"
            return 1
        elif [ "$count" -gt 1 ]; then
            err "More than one TAK Server container: $(echo "$names" | tr '\n' ' ')"
            echo "  Run again with --container NAME for the one to change." >&2
            return 1
        fi
        CONTAINER="$names"
    fi
    local TAK="$CONTAINER" VERSION DB
    VERSION="${TAK#takserver-}"
    DB="takserver-db-${VERSION}"
    # First, before anything that can stop this script: a reboot must not leave PostgreSQL down (ops #2964), whether or not there is
    # a newer PostgreSQL build today.
    local DB_TAK
    DB_TAK=$($DOCKER inspect -f '{{range .Mounts}}{{if eq .Destination "/opt/tak"}}{{.Source}}{{end}}{{end}}' "$DB" 2>/dev/null) || DB_TAK=""
    if [ -n "$DB_TAK" ]; then guard_stale_db_lock "$DB_TAK" || return 1; fi
    local DB_UP CONNECT
    DB_UP=$($DOCKER inspect -f '{{.State.Running}}' "$DB" 2>/dev/null)
    CONNECT=$(db_network_connect "$DB")

    # --- containers that an earlier run kept (or a manual "go back" renamed) use the same data folder as $DB: none may start at boot.
    # Before the "not running" check: "docker start $DB" next to a running one would put two database servers on the data.
    local kept running=""
    for kept in $($DOCKER ps -a --format '{{.Names}}' | grep -E "^${DB}-(pre-pgupdate-[0-9-]+|new)\$" || true); do
        case "$($DOCKER inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$kept" 2>/dev/null)" in
            ''|no) ;;
            *) if $DOCKER update --restart no "$kept" > /dev/null 2>&1; then
                   log "Restart policy of the kept container $kept is now 'no'"
               else
                   warn "Could not turn off the restart policy of $kept. Do it by hand: docker update --restart no $kept"
               fi ;;
        esac
        [ "$($DOCKER inspect -f '{{.State.Running}}' "$kept" 2>/dev/null)" != "true" ] || running="$running $kept"
    done
    # DB_UP is empty when there is no $DB container at all: then there is nothing to restart, so the message below stays.
    if [ -n "$running" ] && [ -n "$DB_UP" ]; then
        err "A kept database server runs on the same data as $DB:$running"
        echo "  This can damage the data. Stop it, restart the real one, then run this again:" >&2
        echo "  docker stop$running && ${CONNECT:+$CONNECT && }docker restart $DB $TAK" >&2
        return 1
    fi
    if [ "$DB_UP" != "true" ]; then
        err "The database container $DB is not running. Start it first: ${CONNECT:+$CONNECT && }docker start $DB"
        return 1
    fi
    if [ -n "$($DOCKER inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$DB" 2>/dev/null)" ]; then
        err "$DB was made by Docker Compose. This script does not change Compose installs: Compose would put the old container back."
        echo "  Rebuild the image and recreate the service by hand: see 'Database image and PostgreSQL updates' in DEPLOYMENT-GUIDE.md." >&2
        echo "  If PostgreSQL does not run in it after a reboot, restart it: docker restart $DB" >&2
        return 1
    fi
    if [ -n "$CONNECT" ]; then
        err "$DB has no Docker network, so TAK Server cannot reach it. Give it back, then run this again:"
        echo "  $CONNECT && docker restart $DB $TAK" >&2
        return 1
    fi
    restart_stuck_db "$DB" "$TAK" || return 1

    # --- the bundle folder: the folder mounted at /opt/tak sits inside it, next to docker/ with the Dockerfiles
    local TAK_DIR BUNDLE_DIR
    TAK_DIR=$($DOCKER inspect -f '{{range .Mounts}}{{if eq .Destination "/opt/tak"}}{{.Source}}{{end}}{{end}}' "$DB")
    BUNDLE_DIR=$(dirname "$TAK_DIR")
    if [ -z "$TAK_DIR" ] || [ ! -d "$BUNDLE_DIR/docker" ] || [ ! -d "$BUNDLE_DIR/tak" ]; then
        err "Could not find the extracted TAK Server bundle (the folder with docker/ and tak/). Looked at: '${BUNDLE_DIR}'."
        echo "  Unzip the takserver-docker ZIP you installed with into a folder, mount it as before, or run the installer's folder again." >&2
        return 1
    fi
    log "TAK Server container: $TAK"
    log "Database container:   $DB"
    log "Bundle folder:        $BUNDLE_DIR"

    # --- where the data lives: it must be in a mounted folder or volume, or it would not survive a new container
    local DATA_DIR ON_MOUNT=false dest
    DATA_DIR=$($DOCKER exec -u postgres "$DB" psql -d cot -tAc 'show data_directory' 2>/dev/null | tr -d '[:space:]')
    if [ -z "$DATA_DIR" ]; then
        err "The database does not answer a query. Look at: docker logs $DB"
        return 1
    fi
    while IFS= read -r dest; do
        [ -n "$dest" ] || continue
        case "$DATA_DIR" in "$dest"|"$dest"/*) ON_MOUNT=true ;; esac
    done < <($DOCKER inspect -f '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' "$DB")
    if [ "$ON_MOUNT" != true ]; then
        err "The data of this database ($DATA_DIR) lives inside the container, not in a mounted folder or volume."
        echo "  A new container would start empty, so this script changes nothing. This is the layout of standard 5.6/5.7 bundles." >&2
        echo "  Take a backup now:  docker exec -u postgres $DB pg_dumpall > tak-db-backup.sql" >&2
        return 1
    fi

    # --- the version the install runs now
    local CUR_VER
    CUR_VER=$(pg_running_version "$DB")
    if [ -z "$CUR_VER" ]; then
        err "Could not read the PostgreSQL version from $DB."
        return 1
    fi
    log "PostgreSQL now: ${CUR_VER}"

    # --- 1. build the new image under a temporary name; the install is not touched
    cd "$BUNDLE_DIR" || return 1
    select_db_dockerfile || return 1
    if ! $DOCKER buildx version &>/dev/null && grep -Eq '^[[:space:]]*ARG[[:space:]]+TARGETARCH' "$DB_DOCKERFILE"; then
        err "This TAK Server bundle needs Docker BuildKit (docker buildx) to build, and it is not installed."
        echo "  Ubuntu/Debian: sudo apt-get install docker-buildx" >&2
        echo "  RHEL/Rocky:    sudo dnf install docker-buildx-plugin (Docker's own repo)" >&2
        return 1
    fi
    patch_db_dockerfile
    local TAG="takserver-db:${VERSION}" NEWTAG="takserver-db:${VERSION}-new" STAMP
    STAMP=$(date +%Y%m%d-%H%M%S)
    local OLD="${DB}-pre-pgupdate-${STAMP}" OLDTAG="takserver-db:${VERSION}-pre-pgupdate-${STAMP}"
    log "Building the new database image (a few minutes). The running install is not touched."
    if ! $DOCKER build --pull --no-cache -t "$NEWTAG" -f "$DB_DOCKERFILE" .; then
        err "The image build failed, so nothing was changed. Fix the cause above (often a download that failed) and run this again."
        return 1
    fi
    local NEW_VER
    NEW_VER=$(pg_image_version "$NEWTAG")
    if [ -z "$NEW_VER" ]; then
        err "Could not read the PostgreSQL version of the new image. Nothing was changed."
        $DOCKER rmi "$NEWTAG" > /dev/null 2>&1 || true
        return 1
    fi
    log "PostgreSQL in the new image: ${NEW_VER}"
    if [ "$FORCE" != true ]; then
        if [ "$NEW_VER" = "$CUR_VER" ]; then
            log "Already up to date: the install runs ${CUR_VER} and a rebuilt image carries the same version. The database was not changed."
            echo "  PostgreSQL publishes new minor versions often; if you expected a newer one, the base image or repository"
            echo "  has not published it yet. Run this again later. (--force swaps anyway.)"
            $DOCKER rmi "$NEWTAG" > /dev/null 2>&1 || true
            return 0
        fi
        if version_lt "$NEW_VER" "$CUR_VER"; then
            err "The new image has an OLDER PostgreSQL (${NEW_VER}) than the one running (${CUR_VER}). Nothing was changed. (--force swaps anyway.)"
            $DOCKER rmi "$NEWTAG" > /dev/null 2>&1 || true
            return 1
        fi
    fi
    # PostgreSQL refuses a data folder owned by another user. The folder belongs to the user the old image runs as.
    local OLD_UID NEW_UID
    OLD_UID=$($DOCKER run --rm --entrypoint id "$($DOCKER inspect -f '{{.Image}}' "$DB")" -u 2>/dev/null | tr -d '[:space:]')
    NEW_UID=$($DOCKER run --rm --entrypoint id "$NEWTAG" -u 2>/dev/null | tr -d '[:space:]')
    if [ -n "$OLD_UID" ] && [ -n "$NEW_UID" ] && [ "$OLD_UID" != "$NEW_UID" ]; then
        err "The new image runs PostgreSQL as uid ${NEW_UID}, the old one as uid ${OLD_UID}, so the data folder would not open. Nothing was changed."
        $DOCKER rmi "$NEWTAG" > /dev/null 2>&1 || true
        return 1
    fi

    # --- 2. what the old container looked like, so the new one matches it
    local NET PORTS RESTART OLD_RESTART
    NET=$($DOCKER inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$DB" | head -1)
    PORTS=$($DOCKER inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}:{{.HostPort}}:{{$p}}{{"\n"}}{{end}}{{end}}' "$DB" | grep . || true)
    # with the retry count of "on-failure:N", so a rollback gives back exactly what was there
    RESTART=$($DOCKER inspect -f '{{.HostConfig.RestartPolicy.Name}}{{if .HostConfig.RestartPolicy.MaximumRetryCount}}:{{.HostConfig.RestartPolicy.MaximumRetryCount}}{{end}}' "$DB")
    OLD_RESTART=${RESTART:-no}
    if [ -z "$NET" ]; then
        err "Could not read the Docker network of $DB. Nothing was changed."
        return 1
    fi

    # --- 2b. an install made before the loopback fix publishes 5432 on every interface. TAK Server reaches the database over the
    # Docker network, so one server does not need that. A second server that connects over the network does.
    local EXPOSED PORT_NOTE=""
    EXPOSED=$(db_port_exposed "$PORTS")
    if [ -n "$EXPOSED" ]; then
        echo ""
        warn "The database port (5432) is published on every network interface of this machine: $(echo "$EXPOSED" | tr '\n' ' ')"
        echo "  Docker bypasses ufw and firewalld, so anyone who can reach this machine can try to connect to the database."
        echo "  TAK Server on this machine does not need that: it reaches the database over the Docker network."
        echo "  Keep it open only if ANOTHER server connects to this database over the network (a two-server setup)."
        if [ "$DB_PORT_MODE" = ask ]; then
            if [ "$ASSUME_YES" = true ]; then
                DB_PORT_MODE=keep
                echo "  --yes was given without --db-loopback, so the port stays as it is. Run again with --db-loopback to close it."
            else
                local port_answer=""
                read -r -p "  Move the database port to this machine only (127.0.0.1)? Answer n for a two-server setup. [Y/n] " port_answer || true
                case "$port_answer" in n|N|no|NO) DB_PORT_MODE=keep ;; *) DB_PORT_MODE=loopback ;; esac
            fi
        fi
        if [ "$DB_PORT_MODE" = loopback ]; then
            PORTS=$(db_port_to_loopback "$PORTS")
            PORT_NOTE="The database port is now on this machine only (127.0.0.1)."
        else
            PORT_NOTE="The database port is still on every network interface (kept on purpose)."
        fi
    fi

    # --- 3. ask, then back up
    echo ""
    echo "  The database goes from PostgreSQL ${CUR_VER} to ${NEW_VER}. TAK Server stops for about 2 to 5 minutes; clients reconnect on their own."
    echo "  A full backup is written first. The old database container and image are kept, so this can be undone."
    if [ "$ASSUME_YES" != true ]; then
        local answer=""
        read -r -p "  Stop TAK Server and switch the database now? [y/N] " answer || true
        case "$answer" in y|Y|yes|YES) ;; *) echo "  Nothing was changed. The new image is kept as $NEWTAG."; return 1 ;; esac
    fi

    local BACKUP="${BUNDLE_DIR}/tak-db-backup-${VERSION}-${STAMP}.sql" BEFORE BEFORE_COUNT
    log "Writing a backup: $BACKUP"
    if ! ( umask 077; $DOCKER exec -u postgres "$DB" pg_dumpall > "$BACKUP" ) || ! tail -n 3 "$BACKUP" | grep -q 'PostgreSQL database cluster dump complete'; then
        err "The backup did not finish (disk full?). Nothing was changed."
        rm -f "$BACKUP"
        return 1
    fi
    log "Backup done: $(du -h "$BACKUP" | cut -f1)"
    BEFORE=$(db_tables "$DB")
    BEFORE_COUNT=$(cot_count "$DB")
    log "Before: ${BEFORE} tables, ${BEFORE_COUNT:-no} rows in cot_router"

    # --- 4. swap. From here on, any failure puts the old container back.
    log "Stopping TAK Server and the database ..."
    if ! $DOCKER stop -t 60 "$TAK" > /dev/null || ! stop_db "$DB" "$DATA_DIR"; then
        err "TAK Server or the database did not stop. Starting both again; nothing was changed."
        $DOCKER start "$DB" > /dev/null 2>&1 || true
        $DOCKER start "$TAK" > /dev/null 2>&1 || true
        return 1
    fi
    if ! $DOCKER rename "$DB" "$OLD" || ! $DOCKER tag "$TAG" "$OLDTAG"; then
        err "Could not rename the old database container. Starting both again; nothing was changed."
        $DOCKER rename "$OLD" "$DB" > /dev/null 2>&1 || true
        $DOCKER start "$DB" > /dev/null 2>&1 || true
        $DOCKER start "$TAK" > /dev/null 2>&1 || true
        return 1
    fi
    # The kept container shares the data folder. With "always" Docker starts it at the next boot, next to the new one.
    if ! $DOCKER update --restart no "$OLD" > /dev/null; then
        err "Could not turn off the restart policy of the old database container."
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    if ! $DOCKER tag "$NEWTAG" "$TAG"; then
        err "Could not tag the new image."
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    local RUN_ARGS=(-it --volumes-from "$OLD" --network "$NET" --network-alias tak-database --name "$DB")
    local p
    while IFS= read -r p; do [ -n "$p" ] && RUN_ARGS+=(-p "${p#:}"); done <<< "$PORTS"
    # Keep a policy the install has (compose installs: unless-stopped). An install made before ops #2549 has none: its containers stayed
    # down after a reboot. The new container gets unless-stopped, and so does TAK Server below.
    case "$RESTART" in ''|no) RESTART=unless-stopped ;; esac
    RUN_ARGS+=(--restart "$RESTART")
    if ! $DOCKER create "${RUN_ARGS[@]}" "$TAG" > /dev/null; then
        err "Could not create the new database container."
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    log "Starting the database on PostgreSQL ${NEW_VER} ..."
    if ! $DOCKER start "$DB" > /dev/null || ! wait_for_db "$DB" 180; then
        err "The new database did not come up. Last lines of its log:"
        $DOCKER logs --tail 15 "$DB" >&2 || true
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi

    # --- 5. prove it: new version, same data, TAK Server connected
    local RUN_VER AFTER AFTER_COUNT
    RUN_VER=$(pg_running_version "$DB")
    AFTER=$(db_tables "$DB")
    AFTER_COUNT=$(cot_count "$DB")
    if [ "$RUN_VER" != "$NEW_VER" ]; then
        err "The new database reports PostgreSQL '${RUN_VER}', not ${NEW_VER}."
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    # Rows may only be the same or more (a client could have written between the backup and the stop).
    if [ "$AFTER" != "$BEFORE" ] || { [[ "$BEFORE_COUNT" =~ ^[0-9]+$ ]] && { ! [[ "$AFTER_COUNT" =~ ^[0-9]+$ ]] || [ "$AFTER_COUNT" -lt "$BEFORE_COUNT" ]; }; }; then
        err "The data does not match. Before: ${BEFORE} tables, ${BEFORE_COUNT:-?} rows in cot_router. After: ${AFTER:-?} tables, ${AFTER_COUNT:-?} rows."
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    log "After:  ${AFTER} tables, ${AFTER_COUNT:-no} rows in cot_router; PostgreSQL ${RUN_VER}"
    log "Starting TAK Server ..."
    $DOCKER start "$TAK" > /dev/null
    if ! wait_for_tak_connection "$DB" 300; then
        err "TAK Server did not connect to the new database within 5 minutes. Look at: docker logs $TAK"
        $DOCKER stop -t 60 "$TAK" > /dev/null 2>&1 || true
        stop_db "$DB" "$DATA_DIR" || true
        roll_back "$DB" "$TAK" "$OLD" "$TAG" "$OLDTAG" "$OLD_RESTART"
        return 1
    fi
    case "$($DOCKER inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$TAK" 2>/dev/null)" in
        ''|no) $DOCKER update --restart unless-stopped "$TAK" > /dev/null 2>&1 \
                   && log "TAK Server will now start by itself after a reboot (restart policy unless-stopped)" \
                   || warn "Could not set a restart policy on $TAK. Set it by hand: docker update --restart unless-stopped $TAK" ;;
    esac

    $DOCKER rmi "$NEWTAG" > /dev/null 2>&1 || true
    echo ""
    log "Done. The database runs PostgreSQL ${RUN_VER} (it was ${CUR_VER}) and TAK Server is connected to it."
    [ -n "$PORT_NOTE" ] && echo "  $PORT_NOTE"
    echo "  Backup:             $BACKUP"
    echo "  Old container kept: $OLD (stopped)"
    echo "  Old image kept:     $OLDTAG"
    echo "  When you are happy (a few days), free the space:  docker rm $OLD && docker rmi $OLDTAG"
    echo "  To go back to the old build now:  docker stop $TAK $DB && docker update --restart no $DB && docker rename $DB ${DB}-new && docker rename $OLD $DB && docker update --restart $RESTART $DB && docker start $DB $TAK"
    return 0
}

# Runs main only when the script is started, not when the CI check sources it for its functions.
# No "set -e": a failed step in the middle of the swap must put the old container back, not end the script where it stands.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
    exit $?
fi
