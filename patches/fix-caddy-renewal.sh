#!/bin/bash
# Fix TAK Server cert renewal - stops unnecessary Caddy stop/start
# Caddy now runs permanently and renews certs automatically
# The renewal script moves from /opt/tak to /usr/local/sbin (it runs as root, so only root must be able to change it).
# Run this patch one time on an install made before that change. A second run is safe.
#
# Run: download it, read it, then run the file (see patches/README.MD):
#   curl -fsSLo fix-caddy-renewal.sh https://raw.githubusercontent.com/takwerx/tak-server-installer/main/patches/fix-caddy-renewal.sh
#   less fix-caddy-renewal.sh
#   sudo bash fix-caddy-renewal.sh

set -e

echo "=========================================="
echo "TAK Server Caddy Renewal Patch"
echo "=========================================="

if [ "$EUID" -ne 0 ]; then 
    echo "Please run as root (use sudo)"
    exit 1
fi

# The renewal script's place is /usr/local/sbin. An install from an earlier version has it in /opt/tak.
if [ -f /usr/local/sbin/takserver-renew-letsencrypt.sh ]; then
    OLD_SCRIPT=/usr/local/sbin/takserver-renew-letsencrypt.sh
elif [ -f /opt/tak/renew-letsencrypt.sh ] && [ ! -L /opt/tak/renew-letsencrypt.sh ]; then
    OLD_SCRIPT=/opt/tak/renew-letsencrypt.sh
else
    echo "ERROR: No renewal script found (/usr/local/sbin/takserver-renew-letsencrypt.sh or /opt/tak/renew-letsencrypt.sh)"
    echo "This patch is for systems that ran the TAK Server Caddy setup script."
    exit 1
fi

# Get domain from existing script
TAK_DOMAIN=$(grep 'TAK_DOMAIN=' "$OLD_SCRIPT" | head -1 | cut -d'"' -f2)

if [ -z "$TAK_DOMAIN" ]; then
    echo "ERROR: Could not detect domain from existing renewal script"
    exit 1
fi

# The domain and the alert emails go into a script that root runs, so they must be plain values
case "$TAK_DOMAIN" in
    [.-]*|*[!A-Za-z0-9.-]*)
        echo "ERROR: The domain name in $OLD_SCRIPT is not a host name. Nothing was changed."
        echo "Run the Caddy setup script again to make a new renewal job."
        exit 1 ;;
esac

echo "Detected domain: $TAK_DOMAIN"

# Get alert emails from existing script
ALERT_EMAILS=$(grep -oP '(?<=for email in ).*?(?=;)' "$OLD_SCRIPT" | head -1)

if [ -z "$ALERT_EMAILS" ]; then
    echo "WARNING: Could not detect alert emails, using root@localhost"
    ALERT_EMAILS="root@localhost"
fi

case "$ALERT_EMAILS" in
    *[!A-Za-z0-9@._+\ -]*)
        echo "ERROR: The alert email list in $OLD_SCRIPT has characters that are not part of an email address. Nothing was changed."
        echo "Edit its 'for email in ...; do' lines so they list only email addresses with a space between them, then run this patch again."
        exit 1 ;;
esac

echo "Alert emails: $ALERT_EMAILS"

# Backup current script, in a folder only root can read
# One name per run (date and time): a second run the same day used to replace the first backup, the customer's original job (ops #1321)
install -d -m 700 /var/backups/takserver-cert-renewal
BACKUP="/var/backups/takserver-cert-renewal/renew-letsencrypt.sh.backup.$(date +%Y%m%d-%H%M%S)"
cp -P "$OLD_SCRIPT" "$BACKUP"
echo "✓ Old script backed up"

# Write new renewal script (mode 700 before any text goes in)
mkdir -p /usr/local/sbin
install -m 700 /dev/null /usr/local/sbin/takserver-renew-letsencrypt.sh
cat > /usr/local/sbin/takserver-renew-letsencrypt.sh << EOFRENEWAL
#!/bin/bash
# TAK Server Let's Encrypt Certificate Renewal
# Caddy runs permanently and renews certs automatically.
# This script just checks if the cert changed and rebuilds the TAK keystore.
# Patched: $(date +%Y-%m-%d)

TAK_DOMAIN="$TAK_DOMAIN"
CERT_DIR="/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/\$TAK_DOMAIN"
LOG_FILE="/var/log/takserver-cert-renewal.log"
JKS_FILE="/opt/tak/certs/files/takserver-le.jks"

log() {
    echo "[\$(date -Is)] \$*" | tee -a "\$LOG_FILE"
}
EOFRENEWAL

cat >> /usr/local/sbin/takserver-renew-letsencrypt.sh << 'EOFFN'

# >>> keystore-swap
# rebuild_keystore CRT KEY NAME JKS: makes TAK Server's keystore from Caddy's certificate and swaps it in only when the
# new one is good. The old keystore is never removed first and /tmp is not used, so a failed keytool, or a leftover file
# from an earlier run, cannot leave TAK Server with no keystore or with a stale one (ops #1321).
# The keystore is built and checked in a work folder that only root can read. The last step, the write into TAK Server's
# folder, runs as the account that owns the keystore (with no terminal): that account makes a new file there and renames
# it over the old one, in one step. This script itself writes nothing in that folder and changes no owner or mode there.
# Returns 0 with the new keystore in place (mode 600), or 1 with the old one untouched. TAK_OWNER is for the tests.
rebuild_keystore() {
    local crt="$1" key="$2" name="$3" jks="$4" owner="${TAK_OWNER:-tak:tak}" work rc=1
    work=$(mktemp -d) || return 1
    if openssl pkcs12 -export -in "$crt" -inkey "$key" -out "$work/le.p12" -name "$name" -password pass:atakatak \
        && keytool -importkeystore -srcstorepass atakatak -deststorepass atakatak -destkeystore "$work/le.jks" \
            -srckeystore "$work/le.p12" -srcstoretype pkcs12 -noprompt \
        && keytool -list -keystore "$work/le.jks" -storepass atakatak > /dev/null 2>&1 \
        && setsid -w runuser -u "${owner%%:*}" -- sh -c '
            umask 077
            new=$(mktemp "${1%/*}/.takserver-le.jks.XXXXXXXX") || exit 1
            if cat > "$new" && mv -fT "$new" "$1"; then exit 0; fi
            rm -f "$new"
            exit 1' sh "$jks" < "$work/le.jks"; then
        rc=0
    fi
    rm -rf "$work"
    return "$rc"
}
# <<< keystore-swap
EOFFN

cat >> /usr/local/sbin/takserver-renew-letsencrypt.sh << EOFRENEWAL

# Check cert exists
if [ ! -f "\$CERT_DIR/\$TAK_DOMAIN.crt" ] || [ ! -f "\$CERT_DIR/\$TAK_DOMAIN.key" ]; then
    log "ERROR: Certificate files not found for \$TAK_DOMAIN"
    
    # The alert needs the mail command. A box with no mail command gets a line in the log instead (ops #2523).
    if command -v mail > /dev/null 2>&1; then
        for email in $ALERT_EMAILS; do
            echo -e "TAK Server cert renewal check FAILED!\n\nTime: \$(date -u '+%Y-%m-%d %H:%M:%S')\nDomain: \$TAK_DOMAIN\nCert files not found in \$CERT_DIR\n\nCheck: ls -la \$CERT_DIR" | mail -s "TAK Certificate Renewal FAILED" "\$email"
        done
    else
        log "No alert email sent: the mail command is not installed on this box."
    fi
    exit 1
fi

# Check if cert is newer than the current JKS
if [ -f "\$JKS_FILE" ] && [ "\$CERT_DIR/\$TAK_DOMAIN.crt" -ot "\$JKS_FILE" ]; then
    log "Certificate has not changed since last keystore build. No action needed."
    exit 0
fi

log "Certificate is newer than keystore. Rebuilding JKS..."

# Build the new keystore beside the old one and swap it in only when it is good (ops #1321)
if ! rebuild_keystore "\$CERT_DIR/\$TAK_DOMAIN.crt" "\$CERT_DIR/\$TAK_DOMAIN.key" "\$TAK_DOMAIN" "\$JKS_FILE"; then
    log "ERROR: Could not build the new keystore. The old keystore is untouched and TAK Server was not restarted."
    exit 1
fi

# Restart TAK Server only (Caddy stays running)
log "Restarting TAK Server to load new certificate..."
systemctl restart takserver

log "Certificate keystore rebuilt and TAK Server restarted."

# Success email (only when the box has the mail command; with none, the job ends with status 0 and a line in the log, ops #2523)
if command -v mail > /dev/null 2>&1; then
    for email in $ALERT_EMAILS; do
        echo -e "TAK Server Let's Encrypt certificate was automatically renewed.\n\nTime: \$(date -u '+%Y-%m-%d %H:%M:%S')\nDomain: \$TAK_DOMAIN\n\nOnly TAK Server was restarted. Caddy and all other services stayed running.\nNo action required." | mail -s "TAK Server Certificate Renewed" "\$email"
    done
else
    log "No alert email sent: the mail command is not installed on this box."
fi
EOFRENEWAL

# Point the timer's unit at the script in /usr/local/sbin, then remove the copy in TAK Server's folder
if [ -f /etc/systemd/system/takserver-cert-renewal.service ] \
    && grep -q '^ExecStart=.*/opt/tak/renew-letsencrypt\.sh' /etc/systemd/system/takserver-cert-renewal.service; then
    sed -i 's|^ExecStart=.*/opt/tak/renew-letsencrypt\.sh.*$|ExecStart=/usr/local/sbin/takserver-renew-letsencrypt.sh|' \
        /etc/systemd/system/takserver-cert-renewal.service
    systemctl daemon-reload
    echo "✓ Renewal timer now runs /usr/local/sbin/takserver-renew-letsencrypt.sh"
fi
if [ -e /opt/tak/renew-letsencrypt.sh ] || [ -L /opt/tak/renew-letsencrypt.sh ]; then
    rm -f /opt/tak/renew-letsencrypt.sh || echo "WARNING: Could not remove the old /opt/tak/renew-letsencrypt.sh. Remove it by hand."
fi

# Enable Caddy to run permanently
systemctl enable caddy
systemctl start caddy

echo ""
echo "=========================================="
echo "Patch Complete!"
echo "=========================================="
echo ""
echo "Changes:"
echo "  ✓ Caddy now runs permanently (no more stop/start)"
echo "  ✓ Renewal script only rebuilds JKS when cert changes"
echo "  ✓ Only TAK Server restarts during renewal (not Caddy)"
echo "  ✓ Renewal script is now /usr/local/sbin/takserver-renew-letsencrypt.sh"
echo "  ✓ Old script backed up to $BACKUP"
echo ""
echo "Test: sudo /usr/local/sbin/takserver-renew-letsencrypt.sh"
echo ""
