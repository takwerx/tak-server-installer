#!/usr/bin/env bash
# Checks that the Docker install takes the TAK ZIP's path as an argument and refuses a wrong
# file (ops #752, an idea from a contributor's PR, takwerx/tak-server-installer PR 30). The function is taken
# out of the script itself. No Docker, no root:
#   bash .github/ci/test_docker_zip_path.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
INSTALL=docker/tak-docker-install.sh
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT

sed -n '/^# BEGIN old_hardened_zip$/,/^# END old_hardened_zip$/p;/^# BEGIN zip_arg$/,/^# END zip_arg$/p' "$INSTALL" > "$work/zip_arg.sh"
if [ "$(wc -l < "$work/zip_arg.sh")" -lt 3 ]; then fail "install script: no zip_arg between the BEGIN and END markers"; echo "$fails check(s) failed"; exit 1; fi
grep -q '^old_hardened_zip()' "$work/zip_arg.sh" || { fail "install script: no old_hardened_zip between the BEGIN and END markers"; echo "$fails check(s) failed"; exit 1; }
sed -n '/^# BEGIN drop_old_hardened$/,/^# END drop_old_hardened$/p' "$INSTALL" > "$work/drop.sh"
grep -q '^drop_old_hardened()' "$work/drop.sh" || { fail "install script: no drop_old_hardened between the BEGIN and END markers"; echo "$fails check(s) failed"; exit 1; }

mkdir -p "$work/elsewhere"
: > "$work/elsewhere/takserver-docker-hardened-5.8-RELEASE-75.zip"
: > "$work/elsewhere/takserver-docker-5.7-RELEASE-43.zip"
: > "$work/elsewhere/notes.zip"
: > "$work/elsewhere/takserver-docker-hardened-5.7-RELEASE-43.zip"
: > "$work/elsewhere/takserver-docker-hardened-5.9-RELEASE-39.zip"

# Run zip_arg in a fresh shell; prints "out=<stdout> err=<stderr> rc=<code>". Args: ARG [folder to cd to first]
run_zip_arg() {
  ( cd "${2:-$work}" || exit 9
    out=$(. "$work/zip_arg.sh"; zip_arg "$1" 2>"$work/err"); rc=$?
    echo "out=$out err=$(cat "$work/err") rc=$rc" )
}

r=$(run_zip_arg "")
[ "$r" = "out= err= rc=0" ] && ok "no argument: prints nothing, no error (the folder scan runs as before)" || fail "no argument: $r"

r=$(run_zip_arg "$work/elsewhere/takserver-docker-hardened-5.8-RELEASE-75.zip")
[ "$r" = "out=$work/elsewhere/takserver-docker-hardened-5.8-RELEASE-75.zip err= rc=0" ] && ok "full path to a hardened ZIP is accepted" || fail "hardened ZIP by full path: $r"

r=$(run_zip_arg "elsewhere/takserver-docker-5.7-RELEASE-43.zip")
case "$r" in "out=$work/elsewhere/takserver-docker-5.7-RELEASE-43.zip err= rc=0"|"out=$(cd "$work" && pwd -P)/elsewhere/takserver-docker-5.7-RELEASE-43.zip err= rc=0") ok "relative path to a standard ZIP becomes a full path" ;; *) fail "relative path: $r" ;; esac

r=$(run_zip_arg "$work/elsewhere/missing.zip")
case "$r" in *"ZIP not found"*"rc=1") ok "a missing file stops with ZIP not found" ;; *) fail "missing file: $r" ;; esac

r=$(run_zip_arg "$work/elsewhere/notes.zip")
case "$r" in *"is not a TAK Server Docker ZIP"*"rc=1") ok "a ZIP that is not a takserver-docker ZIP is refused" ;; *) fail "wrong ZIP name: $r" ;; esac

# The 5.7 hardened ZIP builds its database image FROM Iron Bank, which refuses an anonymous pull (ops #2435). It is refused with the way around; 5.8 and 5.9 hardened and the standard 5.7 ZIP pass.
r=$(run_zip_arg "$work/elsewhere/takserver-docker-hardened-5.7-RELEASE-43.zip")
case "$r" in out=\ err=*"5.7 hardened"*"standard 5.7 ZIP"*"5.8 or later hardened"*"rc=1") ok "the 5.7 hardened ZIP is refused, and the message names the standard 5.7 and 5.8+ ZIPs" ;; *) fail "5.7 hardened ZIP by full path: $r" ;; esac
r=$(run_zip_arg "elsewhere/takserver-docker-hardened-5.7-RELEASE-43.zip")
case "$r" in *"rc=1") ok "the 5.7 hardened ZIP is refused by a relative path too" ;; *) fail "5.7 hardened ZIP by relative path: $r" ;; esac
r=$(run_zip_arg "$work/elsewhere/takserver-docker-hardened-5.9-RELEASE-39.zip")
case "$r" in "out=$work/elsewhere/takserver-docker-hardened-5.9-RELEASE-39.zip err= rc=0") ok "the 5.9 hardened ZIP is accepted" ;; *) fail "5.9 hardened ZIP: $r" ;; esac

# Folder scan: the 5.7 hardened ZIP is left out of the list, the others stay in order.
scan=$(. "$work/zip_arg.sh"; . "$work/drop.sh"; drop_old_hardened a/takserver-docker-5.7-RELEASE-43.zip a/takserver-docker-hardened-5.7-RELEASE-43.zip a/takserver-docker-hardened-5.8-RELEASE-75.zip 2>/dev/null)
[ "$scan" = "$(printf 'a/takserver-docker-5.7-RELEASE-43.zip\na/takserver-docker-hardened-5.8-RELEASE-75.zip')" ] && ok "folder scan leaves the 5.7 hardened ZIP out and keeps the other two" || fail "folder scan: $scan"
scan=$(. "$work/zip_arg.sh"; . "$work/drop.sh"; drop_old_hardened a/takserver-docker-hardened-5.7-RELEASE-43.zip 2>&1)
case "$scan" in *"5.7 hardened bundle"*) ok "folder scan says why it left the 5.7 hardened ZIP out" ;; *) fail "folder scan notice: $scan" ;; esac
# The filter must run before the script counts the ZIPs, or a lone 5.7 hardened ZIP would still be chosen.
filter=$(grep -n 'done < <(drop_old_hardened' "$INSTALL" | head -1 | cut -d: -f1)
count=$(grep -n 'if \[ \${#ZIPS\[@\]} -eq 0 \]; then' "$INSTALL" | head -1 | cut -d: -f1)
if [ -n "$filter" ] && [ -n "$count" ] && [ "$filter" -lt "$count" ]; then ok "the folder scan filter runs before the ZIPs are counted"; else fail "filter line '$filter', count line '$count'"; fi

# The script resolves the argument before its first cd, or a relative path would point at the wrong folder.
first_cd=$(grep -n '^cd "\$INSTALL_DIR"' "$INSTALL" | head -1 | cut -d: -f1)
call=$(grep -n '^NAMED_ZIP=\$(zip_arg' "$INSTALL" | head -1 | cut -d: -f1)
if [ -n "$call" ] && [ -n "$first_cd" ] && [ "$call" -lt "$first_cd" ]; then ok "the argument is resolved before the script changes folder"; else fail "zip_arg runs after cd (call line '$call', cd line '$first_cd')"; fi

# --help and a wrong option must leave before anything is installed.
out=$(bash "$INSTALL" --help 2>&1); rc=$?
case "$out" in *"Usage:"*) [ "$rc" -eq 0 ] && ok "--help prints usage and exits 0" || fail "--help exit code $rc" ;; *) fail "--help printed no usage" "$out" ;; esac
out=$(bash "$INSTALL" --bogus 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "an unknown option exits 1" || fail "unknown option exit code $rc" "$out"
out=$(bash "$INSTALL" "$work/elsewhere/missing.zip" 2>&1); rc=$?
case "$out" in *"ZIP not found"*) [ "$rc" -eq 1 ] && ok "the script itself exits 1 on a missing ZIP, before any install step" || fail "missing ZIP exit code $rc" ;; *) fail "script did not report the missing ZIP" "$out" ;; esac
out=$(bash "$INSTALL" "$work/elsewhere/takserver-docker-hardened-5.7-RELEASE-43.zip" 2>&1); rc=$?
case "$out" in *"5.7 hardened bundle"*) [ "$rc" -eq 1 ] && ok "the script itself exits 1 on the 5.7 hardened ZIP, before any install step" || fail "5.7 hardened ZIP exit code $rc" ;; *) fail "script did not refuse the 5.7 hardened ZIP" "$out" ;; esac

if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
