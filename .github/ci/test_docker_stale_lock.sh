#!/usr/bin/env bash
# A reboot must not leave PostgreSQL down in the database container (ops #2964). Its socket lock file stays in the container, and at
# the next start PostgreSQL finds the process number in it in use again, takes it for a second server and does not start.
# Part 1 needs no Docker: the guard the three scripts add to db-utils/configureInDocker.sh, and that the three copies are the same.
# Part 2 uses a real PostgreSQL container with a planted lock file that names a live process (process 1), so it does not depend on
# which process numbers a start happens to get. Without Docker part 2 is skipped on a workstation and fails in CI.
set -u
cd "$(dirname "$0")/../.." || exit 2
INSTALL=docker/tak-docker-install.sh UPDATE=docker/tak-docker-update-db.sh ENROLL=docker/tak-docker-enable-enrollment.sh
work=$(mktemp -d)
db="stale-lock-db-$$" tak="stale-lock-tak-$$"
cleanup() {
    command -v docker > /dev/null && docker rm -f -v "$db" "$tak" > /dev/null 2>&1
    rm -rf "$work" 2>/dev/null || sudo -n rm -rf "$work"
}
trap cleanup EXIT
failed=0
ok()   { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; [ -z "${2:-}" ] || echo "$2" | sed 's/^/      /'; failed=1; }
block() { sed -n "/^# BEGIN $2\$/,/^# END $2\$/p" "$1"; }

for f in "$INSTALL" "$UPDATE" "$ENROLL"; do
    block "$f" stale_db_lock > "$work/$(basename "$f").lock"
    if [ -s "$work/$(basename "$f").lock" ]; then ok "$f has the stale_db_lock block"; else fail "$f has no stale_db_lock block"; fi
    if grep -qE '^[[:space:]]*(if .*then )?guard_stale_db_lock "' "$f"; then ok "$f calls guard_stale_db_lock"; else fail "$f never calls guard_stale_db_lock"; fi
done
if cmp -s "$work/tak-docker-install.sh.lock" "$work/tak-docker-update-db.sh.lock" \
    && cmp -s "$work/tak-docker-install.sh.lock" "$work/tak-docker-enable-enrollment.sh.lock"; then
    ok "the three copies of the stale_db_lock block are the same"
else
    fail "the stale_db_lock block differs between the scripts (change all three)"
fi
block "$UPDATE" stuck_db > "$work/stuck.sh"
if [ -s "$work/stuck.sh" ] && [ "$(cat "$work/stuck.sh")" = "$(block "$ENROLL" stuck_db)" ]; then
    ok "update-db and enable-enrollment carry the same stuck_db block"
else
    fail "the stuck_db block is missing or differs between $UPDATE and $ENROLL"
fi
[ "$failed" -eq 0 ] || { echo "The scripts do not have the fix."; }

log() { echo "[+] $1"; }; warn() { echo "[!] $1"; }; err() { echo "[ERROR] $1" >&2; }
{ block "$INSTALL" as_root; block "$INSTALL" stale_db_lock; block "$UPDATE" stuck_db; } > "$work/blocks.sh"
# shellcheck disable=SC1091
source "$work/blocks.sh"

new_tak() {   # $1 = folder: a stand-in for tak/ with a db-utils/configureInDocker.sh
    mkdir -p "$1/db-utils"
    cat > "$1/db-utils/configureInDocker.sh" <<'EOF'
#!/bin/bash
[ -s /var/lib/postgresql/data/PG_VERSION ] || initdb -D /var/lib/postgresql/data > /dev/null
# The extra shell keeps process 1 out of the processes PostgreSQL ignores (itself, its parent and its grandparent).
sh -c 'pg_ctl -D /var/lib/postgresql/data -l /var/lib/postgresql/data/start.log -w -t 30 start; true'
tail -f /dev/null
EOF
    chmod -R 755 "$1"
}

if declare -F guard_stale_db_lock > /dev/null; then
    new_tak "$work/t1"; script="$work/t1/db-utils/configureInDocker.sh"
    cp "$script" "$work/original.sh"
    # A user who can write the file must not be asked for a password: here as_root fails if it is called.
    ( as_root() { return 1; }; guard_stale_db_lock "$work/t1" ) > "$work/out.txt" 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$script")" = '#!/bin/bash' ] && sed -n 2p "$script" | grep -qF 'stale-db-lock' \
        && [ "$(sed 2d "$script")" = "$(cat "$work/original.sh")" ] && [ -x "$script" ]; then
        ok "the guard is line 2 of the start-up script, the rest and the mode stay, without sudo"
    else
        fail "the guard was not added as line 2 (exit $rc)" "$(cat "$work/out.txt" "$script")"
    fi
    cp "$script" "$work/once.sh"
    guard_stale_db_lock "$work/t1" > "$work/out.txt" 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && cmp -s "$script" "$work/once.sh" && [ ! -s "$work/out.txt" ]; then ok "a second run changes nothing"; else fail "a second run changed the script or spoke (exit $rc)" "$(cat "$work/out.txt")"; fi
    guard_stale_db_lock "$work/none" > "$work/out.txt" 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && grep -qF '[!]' "$work/out.txt"; then ok "no start-up script: a warning, not an error"; else fail "no start-up script: exit $rc" "$(cat "$work/out.txt")"; fi

    # The hardened TAK Server health check holds a saved checksum of this script. An existing box has the old one.
    hash_of() { sha256sum < "$1" | cut -d ' ' -f 1; }
    saved() { sed -n '1s/ .*//p' "$1/health/takserver/critical_file_checksums.txt"; }
    save() {   # $1 = tak/ folder, $2 = checksum: a list in the health check's format, with one unrelated line
        printf '%s */opt/tak/db-utils/configureInDocker.sh\n%064d */opt/tak/other.sh\n' "$2" 0 > "$1/health/takserver/critical_file_checksums.txt"
    }
    new_checked_tak() {   # the script without a newline at the end, as TAK ships it, and its saved checksum
        new_tak "$1"; mkdir -p "$1/health/takserver"
        printf '%s' "$(cat "$1/db-utils/configureInDocker.sh")" > "$work/nonl.sh"
        cat "$work/nonl.sh" > "$1/db-utils/configureInDocker.sh"
        save "$1" "$(hash_of "$1/db-utils/configureInDocker.sh")"
    }
    new_checked_tak "$work/c1"; script="$work/c1/db-utils/configureInDocker.sh"; before=$(saved "$work/c1")
    guard_stale_db_lock "$work/c1" > "$work/out.txt" 2>&1; rc=$?
    { head -n 1 "$script"; tail -n +3 "$script"; } > "$work/plain.sh"
    if [ "$rc" -eq 0 ] && [ "$(hash_of "$work/plain.sh")" = "$before" ]; then ok "the guard is the only byte change to the script"; else fail "the guard changed other bytes (exit $rc)" "$(cat "$work/out.txt")"; fi
    if [ "$(saved "$work/c1")" = "$(hash_of "$script")" ] && grep -qF '/opt/tak/other.sh' "$work/c1/health/takserver/critical_file_checksums.txt"; then
        ok "the saved checksum follows the guard, so TAK Server stays healthy"
    else
        fail "the saved checksum is stale: TAK Server shows unhealthy" "$(cat "$work/out.txt" "$work/c1/health/takserver/critical_file_checksums.txt")"
    fi
    save "$work/c1" "$before"
    guard_stale_db_lock "$work/c1" > "$work/out.txt" 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && [ "$(saved "$work/c1")" = "$(hash_of "$script")" ]; then ok "a second run repairs a checksum left stale"; else fail "a second run left the checksum stale (exit $rc)" "$(cat "$work/out.txt")"; fi
    new_checked_tak "$work/c2"; before=$(saved "$work/c2")
    printf '\necho changed-by-someone\n' >> "$work/c2/db-utils/configureInDocker.sh"
    guard_stale_db_lock "$work/c2" > "$work/out.txt" 2>&1; rc=$?
    if [ "$rc" -eq 0 ] && [ "$(saved "$work/c2")" = "$before" ]; then ok "a script changed by someone else stays flagged"; else fail "the checksum of a changed script was accepted (exit $rc)" "$(cat "$work/out.txt")"; fi

    # An install made with sudo: tak/ belongs to root and the script runs as a normal user.
    if [ "$(id -u)" -ne 0 ] && sudo -n true 2>/dev/null; then
        new_checked_tak "$work/t2"; sudo chown -R 0:0 "$work/t2"
        guard_stale_db_lock "$work/t2" > "$work/out.txt" 2>&1; rc=$?
        if [ "$rc" -eq 0 ] && grep -qF 'stale-db-lock' "$work/t2/db-utils/configureInDocker.sh" \
            && [ "$(saved "$work/t2")" = "$(hash_of "$work/t2/db-utils/configureInDocker.sh")" ] \
            && [ "$(stat -c '%u:%g %a' "$work/t2/db-utils/configureInDocker.sh")" = "0:0 755" ]; then
            ok "a root-owned tak/: guard and checksum are written, owner, group and mode stay"
        else
            fail "a root-owned tak/: exit $rc" "$(cat "$work/out.txt"; ls -l "$work/t2/db-utils")"
        fi
    else
        echo "SKIP  root-owned tak/ (needs a normal user with sudo that asks no password)"
    fi
fi

if ! docker info > /dev/null 2>&1; then
    if [ -n "${CI:-}" ]; then fail "no Docker on the CI runner: the PostgreSQL part did not run"; else echo "SKIP  the PostgreSQL part (no Docker here)"; fi
    exit "$failed"
fi

answers() {   # waits until PostgreSQL in the container answers. $1 = tries
    local i=0
    while [ "$i" -lt "$1" ]; do
        docker exec -u postgres "$db" pg_isready -q -h localhost > /dev/null 2>&1 && return 0
        sleep 1; i=$((i + 1))
    done
    return 1
}
refused() { docker exec "$db" grep -c 'lock file "/var/run/postgresql/.s.PGSQL.5432.lock" already exists' /var/lib/postgresql/data/start.log 2>/dev/null || true; }
plant() {   # what a reboot leaves behind: PostgreSQL gone, its socket lock file still there, naming a process number in use
    docker exec -u postgres "$db" pg_ctl -D /var/lib/postgresql/data -m fast -w stop > /dev/null 2>&1
    docker exec -u postgres "$db" sh -c 'echo 1 > /var/run/postgresql/.s.PGSQL.5432.lock' || return 1
    docker restart -t 1 "$db" > /dev/null
}
stays_down() {   # $1 = how many refusals the log held before the restart
    local i=0
    while [ "$i" -lt 40 ]; do
        [ "$(refused)" -gt "$1" ] && return 0
        sleep 1; i=$((i + 1))
    done
    return 1
}

new_tak "$work/pg"
if ! docker run -d --name "$db" --user postgres -e PATH=/usr/lib/postgresql/15/bin:/usr/bin:/bin -v "$work/pg":/opt/tak \
    --entrypoint /opt/tak/db-utils/configureInDocker.sh postgres:15-bookworm > /dev/null; then
    fail "could not start the PostgreSQL container"; exit 1
fi
if ! answers 90; then fail "PostgreSQL did not start in the test container" "$(docker logs "$db" 2>&1 | tail -n 20)"; exit 1; fi

n=$(refused); plant
if stays_down "$n" && ! answers 3; then
    ok "without the guard, a stale lock file that names a live process keeps PostgreSQL down"
else
    fail "the planted lock file did not stop PostgreSQL, so this test proves nothing" "$(docker exec "$db" tail -n 20 /var/lib/postgresql/data/start.log 2>&1)"
fi

if ! declare -F guard_stale_db_lock > /dev/null; then
    fail "the scripts have no guard: PostgreSQL stays down after a reboot"
    exit 1
fi
# The stuck box, as update-db and enable-enrollment find it: the database container is up, PostgreSQL inside it is not.
docker run -d --name "$tak" --entrypoint sleep postgres:15-bookworm 600 > /dev/null || { fail "could not start the second container"; exit 1; }
tak_started=$(docker inspect -f '{{.State.StartedAt}}' "$tak")
guard_stale_db_lock "$work/pg" > /dev/null || fail "the guard could not be added"
# shellcheck disable=SC2034  # read by restart_stuck_db
DOCKER=docker
STUCK_DB_POLL_SECONDS=1 restart_stuck_db "$db" "$tak" > "$work/out.txt" 2>&1; rc=$?
if [ "$rc" -eq 0 ] && answers 5; then ok "a stuck database container gets PostgreSQL back"; else fail "the stuck database did not come back (exit $rc)" "$(cat "$work/out.txt"; docker exec "$db" tail -n 20 /var/lib/postgresql/data/start.log 2>&1)"; fi
if [ "$(docker inspect -f '{{.State.StartedAt}}' "$tak")" != "$tak_started" ]; then ok "TAK Server's container is restarted after it"; else fail "the TAK Server container was not restarted"; fi

# The same planted lock again, same container: the guard clears it at each start.
n=$(refused); plant
if answers 60 && [ "$(refused)" -eq "$n" ]; then ok "with the guard, PostgreSQL starts over a stale lock file"; else fail "PostgreSQL did not start over the planted lock file" "$(docker exec "$db" tail -n 20 /var/lib/postgresql/data/start.log 2>&1)"; fi

started=$(docker inspect -f '{{.State.StartedAt}}' "$db")
STUCK_DB_POLL_SECONDS=1 restart_stuck_db "$db" "$tak" > "$work/out.txt" 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ "$(docker inspect -f '{{.State.StartedAt}}' "$db")" = "$started" ] && [ ! -s "$work/out.txt" ]; then
    ok "a healthy database is not restarted"
else
    fail "a healthy database was touched (exit $rc)" "$(cat "$work/out.txt")"
fi

exit "$failed"
