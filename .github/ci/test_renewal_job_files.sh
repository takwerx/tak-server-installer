#!/usr/bin/env bash
# Checks where the certificate renewal job keeps its script and how it puts the new keystore in place (ops #2486).
# The job runs as root from a systemd timer. TAK Server's folders (/opt/tak and all below it) belong to the tak account.
# So the rules are:
#   - The job's script is in /usr/local/sbin with mode 700, and the timer's unit runs it from there. No script writes
#     it, or a copy of it, in /opt/tak.
#   - The job builds the keystore in its own work folder. The write into TAK Server's folder is done by the account
#     that owns the keystore, and it changes one name there: the keystore. The job does no chown, chmod, cp or mv
#     in that folder itself.
#   1. The source of the three scripts that carry the job (Caddy setup, Hardening, patches/fix-caddy-renewal.sh)
#   2. The keystore function, run on a scratch folder that already has other things in it: a link with the name
#      older versions used for the new file, a link with the keystore's name, a folder with the keystore's name
#   3. The same with the real runuser and a second account. This part needs root, or sudo without a password (the CI
#      runner has it), and is skipped with a message where there is none.
# Parts 2 and 3 need GNU mv (Linux). No TAK Server, no network:
#   bash .github/ci/test_renewal_job_files.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 2
CADDY=ubuntu-22.04/Ubuntu_22.04_Caddy_setup.sh
HARDEN=ubuntu-22.04/Ubuntu_22.04_TAK_Server_Hardening.sh
PATCH=patches/fix-caddy-renewal.sh
NEW=/usr/local/sbin/takserver-renew-letsencrypt.sh
OLD=/opt/tak/renew-letsencrypt.sh
fails=0

ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; shift; [ "$#" -gt 0 ] && printf '     %s\n' "$@"; fails=$((fails + 1)); }

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo -n"; fi
work=$(mktemp -d)
rootdir=""
# shellcheck disable=SC2086
trap 'rm -rf "$work"; [ -n "$rootdir" ] && $SUDO rm -rf "$rootdir"' EXIT

block_of() { sed -n '/^# >>> keystore-swap/,/^# <<< keystore-swap/p' "$1"; }
code_of()  { grep -vE '^[[:space:]]*#' "$1"; }   # FILE without its comment lines
mode_of()  { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# ---- 1. the source ------------------------------------------------------------------------------------------
for f in "$CADDY" "$HARDEN" "$PATCH"; do
    # 1a. nothing writes, runs or changes the mode of a renewal script in /opt/tak (reading it and removing it is fine)
    if code_of "$f" | grep -nE "(>>?|tee( -a)?|chmod[^|;&]*|chown[^|;&]*|ExecStart=[^|]*|bash|sh|cp[^|;&]*|mv[^|;&]*)[[:space:]]+\"?$OLD" > "$work/hits.txt"; then
        fail "$f: writes or runs $OLD (the script's place is $NEW)" "$(head -n 5 "$work/hits.txt")"
    else ok "$f: does not write or run a renewal script in /opt/tak"; fi
    # 1b. the script is made with mode 700 before any text goes in, and no later command changes its mode
    first_write=$(grep -nE "^[[:space:]]*cat > $NEW " "$f" | head -n 1 | cut -d: -f1)
    made=$(grep -nE "^[[:space:]]*install -m 700 /dev/null $NEW\$" "$f" | head -n 1 | cut -d: -f1)
    if [ -z "$first_write" ]; then fail "$f: does not write $NEW"
    elif [ -z "$made" ] || [ "$made" -gt "$first_write" ]; then fail "$f: $NEW is not made with 'install -m 700 /dev/null' before the first write"
    elif code_of "$f" | grep -nE "(chmod|chown)[^|;&]*$NEW" > "$work/hits.txt"; then fail "$f: changes the mode or owner of $NEW after it is made" "$(head -n 3 "$work/hits.txt")"
    else ok "$f: makes $NEW with mode 700 before the first write"; fi
    # 1c. the copy of the script from before is not kept in /opt/tak
    if code_of "$f" | grep -nE '/opt/tak/[^ "]*renew-letsencrypt\.sh\.backup' > "$work/hits.txt"; then
        fail "$f: keeps a copy of the renewal script in /opt/tak" "$(head -n 3 "$work/hits.txt")"
    else ok "$f: keeps no copy of the renewal script in /opt/tak"; fi
    # 1d. the keystore function: built in the work folder, handed over by the owner's account, no owner or mode change
    block_of "$f" > "$work/block.sh"
    if [ "$(wc -l < "$work/block.sh")" -lt 10 ]; then fail "$f: no keystore-swap block"; continue; fi
    if code_of "$work/block.sh" | grep -nwE 'chown|chmod|cp|install|ln' > "$work/hits.txt"; then
        fail "$f: the keystore function uses chown, chmod, cp, install or ln" "$(head -n 3 "$work/hits.txt")"
    elif ! grep -q -- '-out "\$work/' "$work/block.sh" || ! grep -q -- '-destkeystore "\$work/' "$work/block.sh"; then
        fail "$f: the keystore function does not build the keystore in its work folder"
    elif ! grep -qE 'setsid -w runuser -u "\$\{owner%%:\*\}" -- ' "$work/block.sh"; then
        fail "$f: the keystore function does not hand the last write to the keystore's owner (setsid -w runuser -u)"
    elif ! grep -qF 'mv -fT "$new" "$1"' "$work/block.sh" || code_of "$work/block.sh" | grep -w 'mv' | grep -qvF 'mv -fT "$new" "$1"'; then
        fail "$f: the only mv in the keystore function must be 'mv -fT' from the new file to the keystore"
    else ok "$f: keystore function builds in its work folder and the owner's account does the last write"; fi
done
# 1e. the unit the Caddy script writes runs the script from /usr/local/sbin
if grep -qx "ExecStart=$NEW" "$CADDY" && [ "$(grep -c '^ExecStart=' "$CADDY")" = 1 ]; then ok "$CADDY: the timer's unit runs $NEW"
else fail "$CADDY: the timer's unit does not run $NEW" "$(grep -n '^ExecStart=' "$CADDY")"; fi

# ---- 2. the keystore function on a folder that has other things in it ------------------------------------------------
if ! mv --version 2>/dev/null | grep -q GNU; then
    echo "skip parts 2 and 3: this mv is not GNU mv (the CI runner and the Linux boxes have it)"
    if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
    echo "all checks passed"; exit 0
fi
bin="$work/bin"; mkdir -p "$bin"
cat > "$bin/openssl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do [ "$1" = "-out" ] && { echo p12 > "$2"; break; }; shift; done
exit 0
EOF
cat > "$bin/keytool" <<'EOF'
#!/bin/sh
case "$*" in
  *-importkeystore*) prev=""; for a in "$@"; do [ "$prev" = "-destkeystore" ] && echo NEWJKS > "$a"; prev="$a"; done ;;
esac
exit 0
EOF
chmod +x "$bin"/*
# Part 2 does not run as root, so its runuser runs the command as the current user. Part 3 uses the real one.
ubin="$work/ubin"; mkdir -p "$ubin"; cp "$bin"/* "$ubin/"
printf '#!/bin/sh\n[ "$1" = "-u" ] || exit 64\nshift 2\n[ "$1" = "--" ] && shift\nexec "$@"\n' > "$ubin/runuser"
chmod +x "$ubin"/*

block_of "$CADDY" > "$work/fn.sh"
# shellcheck disable=SC1091
. "$work/fn.sh"
export TAK_OWNER="$(id -un):$(id -gn)"
setup() {  # a new scratch folder D: D/files is TAK Server's folder, D/other is a place the job has no business in
    D=$(mktemp -d "$work/case.XXXXXX"); mkdir -p "$D/files" "$D/other"
    echo crt > "$D/c.crt"; echo key > "$D/c.key"
    echo KEEP > "$D/other/kept-file"; chmod 640 "$D/other/kept-file"
    JKS="$D/files/takserver-le.jks"
}
run_fn() { PATH="$ubin:$PATH" rebuild_keystore "$D/c.crt" "$D/c.key" tak.example.com "$JKS" > "$D/out.txt" 2>&1; rc=$?; }
kept() { [ "$(cat "$D/other/kept-file")" = "KEEP" ] && [ "$(mode_of "$D/other/kept-file")" = "640" ] && [ "$(ls -A "$D/other")" = "kept-file" ]; }

# 2a. a link with the name older versions used for the new file ($$ here is this shell, the one that runs the function)
setup; echo OLDJKS > "$JKS"
ln -s "$D/other/kept-file" "$D/files/.takserver-le.jks.new.$$"
run_fn
if [ "$rc" -eq 0 ] && kept && [ "$(cat "$JKS")" = "NEWJKS" ] && [ "$(mode_of "$JKS")" = "600" ] && [ ! -L "$JKS" ]; then
    ok "keystore: a link beside the keystore is not followed: the file it points at is not changed"
else fail "keystore: a link beside the keystore was followed (rc $rc, the other file: $(cat "$D/other/kept-file") mode $(mode_of "$D/other/kept-file"))"; fi

# 2b. the keystore's own name is a link: the link is replaced by the new file, the file it points at is not changed
setup; ln -s "$D/other/kept-file" "$JKS"
run_fn
if [ "$rc" -eq 0 ] && kept && [ ! -L "$JKS" ] && [ "$(cat "$JKS")" = "NEWJKS" ] && [ "$(mode_of "$JKS")" = "600" ]; then
    ok "keystore: a link with the keystore's name is replaced by the new file, not followed"
else fail "keystore: a link with the keystore's name (rc $rc, still a link: $([ -L "$JKS" ] && echo yes || echo no), the other file: $(cat "$D/other/kept-file"))"; fi

# 2c. the keystore's name is a folder: an error, and nothing is put inside that folder
setup; mkdir "$JKS"
run_fn
if [ "$rc" -ne 0 ] && [ -z "$(ls -A "$JKS")" ] && [ "$(ls -A "$D/files")" = "takserver-le.jks" ] && kept; then
    ok "keystore: a folder with the keystore's name gives an error, and no file is left in or beside it"
else fail "keystore: a folder with the keystore's name (rc $rc, in it: $(ls -A "$JKS" | tr '\n' ' '), beside it: $(ls -A "$D/files" | tr '\n' ' '))"; fi

# 2d. a good run leaves one file in the folder: the keystore
setup; echo OLDJKS > "$JKS"; chmod 644 "$JKS"
run_fn
if [ "$rc" -eq 0 ] && [ "$(cat "$JKS")" = "NEWJKS" ] && [ "$(mode_of "$JKS")" = "600" ] && [ "$(ls -A "$D/files")" = "takserver-le.jks" ]; then
    ok "keystore: a good run leaves the new keystore (mode 600) and no other file"
else fail "keystore: good run (rc $rc, files: $(ls -A "$D/files" | tr '\n' ' '), mode $(mode_of "$JKS"))" "$(tail -n 3 "$D/out.txt")"; fi

# ---- 3. as root, with the real runuser and a second account ----------------------------------------------------------
if ! command -v runuser > /dev/null 2>&1 || ! id nobody > /dev/null 2>&1 || ! $SUDO true 2>/dev/null; then
    echo "skip part 3: needs runuser, the account 'nobody', and root or sudo without a password (the CI runner has them)"
else
    rootdir=$($SUDO mktemp -d /tmp/renewal-job-files.XXXXXX)
    $SUDO chmod 755 "$rootdir"
    $SUDO mkdir "$rootdir/bin"; $SUDO cp "$bin/openssl" "$bin/keytool" "$work/fn.sh" "$rootdir/bin/"
    # The case runs in one root shell: it makes the folders, runs the function, and prints what it finds after.
    # "tak" is a folder the second account owns (as the tak account owns /opt/tak); "private" is root's, mode 700.
    cat > "$work/rootcase.sh" <<'EOF'
#!/bin/bash
set -u
top="$1"; name="$2"
PATH="$top/bin:/usr/sbin:/usr/bin:/sbin:/bin"; export PATH
export TAK_OWNER="nobody:$(id -gn nobody)"
. "$top/bin/fn.sh"
d="$top/$name"; mkdir -p "$d/tak/certs/files" "$d/private"; chmod 755 "$d"; chmod 700 "$d/private"
echo crt > "$d/private/c.crt"; echo key > "$d/private/c.key"
echo KEEP > "$d/private/kept-file"; chmod 600 "$d/private/kept-file"
jks="$d/tak/certs/files/takserver-le.jks"
case "$name" in
  good)     echo OLDJKS > "$jks" ;;
  beside)   ln -s "$d/private/kept-file" "$d/tak/certs/files/.takserver-le.jks.new.$$" ;;
  jkslink)  ln -s "$d/private/kept-file" "$jks" ;;
  folder)   rmdir "$d/tak/certs/files"; ln -s "$d/private" "$d/tak/certs/files" ;;
esac
chown -R -h nobody "$d/tak"
rebuild_keystore "$d/private/c.crt" "$d/private/c.key" tak.example.com "$jks" > "$d/out.txt" 2>&1
echo "rc=$?"
echo "kept=$(cat "$d/private/kept-file")|$(stat -c '%U|%a' "$d/private/kept-file")"
echo "private=$(ls -A "$d/private" | tr '\n' ' ')"
echo "jks=$(stat -c '%F|%U|%a' "$jks" 2>/dev/null)|$(cat "$jks" 2>/dev/null)"
EOF
    $SUDO cp "$work/rootcase.sh" "$rootdir/bin/rootcase.sh"
    root_case() { $SUDO bash "$rootdir/bin/rootcase.sh" "$rootdir" "$1" > "$work/root-$1.txt" 2>&1; }
    has() { grep -qxF -- "$2" "$work/root-$1.txt"; }
    untouched() { has "$1" 'kept=KEEP|root|600'; }
    shown() { tr '\n' ';' < "$work/root-$1.txt"; }

    root_case good
    if has good 'rc=0' && has good 'jks=regular file|nobody|600|NEWJKS' && untouched good; then
        ok "as root: good run: the new keystore belongs to the keystore's account, mode 600"
    else fail "as root: good run" "$(shown good)" "$($SUDO tail -n 3 "$rootdir/good/out.txt" 2>/dev/null)"; fi

    root_case beside
    if has beside 'rc=0' && untouched beside && has beside 'private=c.crt c.key kept-file ' && has beside 'jks=regular file|nobody|600|NEWJKS'; then
        ok "as root: a link beside the keystore is not followed: root's file keeps its content, owner and mode"
    else fail "as root: a link beside the keystore was followed" "$(shown beside)"; fi

    root_case jkslink
    if has jkslink 'rc=0' && untouched jkslink && has jkslink 'jks=regular file|nobody|600|NEWJKS'; then
        ok "as root: a link with the keystore's name is replaced by the new file: root's file is not changed"
    else fail "as root: a link with the keystore's name" "$(shown jkslink)"; fi

    root_case folder
    if has folder 'rc=1' && untouched folder && has folder 'private=c.crt c.key kept-file '; then
        ok "as root: the keystore's folder is a link to a folder of root's: an error, and nothing is written there"
    else fail "as root: the keystore's folder is a link to a folder of root's: something was written there" "$(shown folder)"; fi
fi

if [ "$fails" -gt 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "all checks passed"
