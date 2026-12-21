#!/bin/bash
##TAK Server Hardening Script for Ubuntu 22.04
##Combines: Reliability + Guard Dog + Monitoring + Alerting
##January 2026

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
set -e

echo "=========================================="
echo "TAK Server Hardening & Monitoring Setup"
echo "=========================================="
echo ""
echo "This script will configure:"
echo "  - Systemd soft-start and auto-restart"
echo "  - 4GB swap for memory stability"
echo "  - Port 8089 health monitoring"
echo "  - OOM (Out of Memory) detection"
echo "  - TCP keepalive tuning for dead connections"
echo "  - Let's Encrypt certificate expiry alerts"
echo "  - Disk space monitoring"
echo "  - PostgreSQL connection monitoring"
echo "  - Email and SMS alerts"
echo ""

# Check if running as root
if [ "$EUID" -ne 0 ]; then 
    echo "Please run as root or with sudo"
    exit 1
fi

# Check if TAK Server is installed
if [ ! -d "/opt/tak" ]; then
    echo "ERROR: TAK Server not found at /opt/tak"
    echo "Please install TAK Server first"
    exit 1
fi

# Certificate file permissions (ops #832, ops #838). Every keystore (the CA signing keystores, admin.p12, user.p12, takserver.jks,
# takserver-le.jks and the others) and the CA private keys get owner tak and mode 600: only TAK Server (user tak) reads them.
# New installs get this from the install script; this does the same on a server installed before that. No restart, and safe to
# run again. The truststores are not changed (no private key; they are copied to phones). To copy admin.p12 off the server,
# use root (scp root@...) or sudo. The two functions are copies of the ones in
# Ubuntu_22.04_TAK_Server_install.sh (the CI check .github/ci/test_ca_key_modes.sh fails if the copies differ).
# BEGIN lock_key_files
# One file: owner-only for OWNER. A missing file is fine, and a link is never followed. Arguments: FILE OWNER.
lock_key_file() {
    { [ -f "$1" ] && [ ! -L "$1" ]; } || return 0
    chown -h "$2" "$1" && chmod 600 "$1"
}

# Every file in FOLDER (default /opt/tak/certs/files) that holds a private key gets OWNER (default tak:tak) and mode 600:
# every keystore (*.jks and *.p12: the CA signing keystores, admin, user, takserver, takserver-le and any client certificate
# made with makeCert.sh) except a truststore (its name has "truststore" in it: it holds certificates only and is copied to phones),
# and the CA private keys (<CA>.key of each signing keystore, ca-do-not-share.key, root-ca-do-not-share.key).
# Safe to run again. Returns 1 if a file could not be changed.
lock_key_files() {
    local dir="${1:-/opt/tak/certs/files}" owner="${2:-tak:tak}" f rc=0
    [ -d "$dir" ] || return 0
    for f in "$dir"/*.jks "$dir"/*.p12; do
        case "${f##*/}" in *truststore*) continue ;; esac
        lock_key_file "$f" "$owner" || rc=1
        case "${f##*/}" in *-signing.*) lock_key_file "${f%-signing.*}.key" "$owner" || rc=1 ;; esac
    done
    for f in "$dir"/ca-do-not-share.key "$dir"/root-ca-do-not-share.key; do
        lock_key_file "$f" "$owner" || rc=1
    done
    return $rc
}
# END lock_key_files
if lock_key_files /opt/tak/certs/files tak:tak; then
    echo "✓ Keystores and CA keys (admin.p12, user.p12, takserver.jks, CA signing keystores): owner tak, mode 600"
else
    echo "⚠ WARNING: Could not set owner tak and mode 600 on every keystore and CA key in /opt/tak/certs/files"
    echo "  Check them: ls -l /opt/tak/certs/files/*.p12 /opt/tak/certs/files/*.jks /opt/tak/certs/files/*.key"
fi
echo ""

# Check for unattended-upgrades running
echo "Checking for system upgrades in progress..."
if pgrep -f "/usr/bin/unattended-upgrade$" > /dev/null; then
    echo ""
    echo "************************************************************"
    echo "  YOUR OPERATING SYSTEM IS CURRENTLY DOING UPGRADES"
    echo "  We need to wait until this is done."
    echo "  The process will auto-start once updates are complete."
    echo "************************************************************"
    echo ""
    
    SECONDS=0
    while pgrep -f "/usr/bin/unattended-upgrade$" > /dev/null; do
        printf "\rWaiting... %02d:%02d elapsed" $((SECONDS/60)) $((SECONDS%60))
        sleep 2
    done
    
    echo ""
    echo ""
    echo "✓ System updates complete! Starting hardening setup now..."
    echo ""
    sleep 2
else
    echo "✓ No system upgrades in progress, continuing..."
    echo ""
fi


echo ""
echo "=========================================="
echo "Step 1: SSH Port Reconfiguration (Optional)"
echo "=========================================="
echo ""
echo "⚠️  Your SSH port 22 is likely being hammered by automated attacks."
echo "   Changing to a non-standard port significantly reduces attack attempts."
echo ""

read -p "Would you like to reconfigure your SSH port? (y/n): " CHANGE_SSH_PORT

if [[ $CHANGE_SSH_PORT =~ ^[Yy]$ ]]; then
    echo ""
    echo "TAK Server uses these ports (DO NOT use these for SSH):"
    echo "  22   - Current SSH (will be closed after change)"
    echo "  80   - Let's Encrypt HTTP (if using Caddy)"
    echo "  443  - Let's Encrypt HTTPS (if using Caddy)"
    echo "  5432 - PostgreSQL database"
    echo "  8080 - Health check endpoint"
    echo "  8089 - TAK client TLS connections"
    echo "  8443 - TAK web UI"
    echo "  8446 - TAK certificate enrollment"
    echo ""
    echo "Recommended SSH ports: 2222, 2020, 4444, 5555, 9999"
    echo ""
    
    # Port selection with double confirmation
    while true; do
        read -p "Enter new SSH port (1024-65535): " NEW_SSH_PORT
        
        # Validate port number
        if ! [[ "$NEW_SSH_PORT" =~ ^[0-9]+$ ]] || [ "$NEW_SSH_PORT" -lt 1024 ] || [ "$NEW_SSH_PORT" -gt 65535 ]; then
            echo "ERROR: Port must be between 1024 and 65535"
            continue
        fi
        
        # Check for reserved TAK Server ports
        RESERVED_PORTS=(22 80 443 5432 8080 8089 8443 8446)
        PORT_RESERVED=false
        for reserved in "${RESERVED_PORTS[@]}"; do
            if [ "$NEW_SSH_PORT" -eq "$reserved" ]; then
                echo "ERROR: Port $NEW_SSH_PORT is reserved for TAK Server or current SSH"
                PORT_RESERVED=true
                break
            fi
        done
        
        if [ "$PORT_RESERVED" = true ]; then
            continue
        fi
        
        # Confirm port
        read -p "Confirm new SSH port: " NEW_SSH_PORT_CONFIRM
        
        if [ "$NEW_SSH_PORT" = "$NEW_SSH_PORT_CONFIRM" ]; then
            break
        else
            echo "ERROR: Ports do not match. Please try again."
            echo ""
        fi
    done
    
    echo ""
    echo "Configuring SSH to use port $NEW_SSH_PORT..."
    
    # Change the port. The script runs with set -e, which would stop it half-way here (config edited, firewall not yet open)
    # and lock you out at the next SSH restart or reboot. So every step is checked by hand, and any failure puts it all back (ops #1321).
    # >>> ssh-port
    apply_ssh_port() {
        cp /etc/ssh/sshd_config /etc/ssh/sshd_config.backup || return 1

        # Update SSH port
        if grep -q "^Port " /etc/ssh/sshd_config; then
            sed -i "s/^Port .*/Port $NEW_SSH_PORT/" /etc/ssh/sshd_config || return 1
        elif grep -q "^#Port " /etc/ssh/sshd_config; then
            sed -i "s/^#Port .*/Port $NEW_SSH_PORT/" /etc/ssh/sshd_config || return 1
        else
            echo "Port $NEW_SSH_PORT" >> /etc/ssh/sshd_config || return 1
        fi

        # Open new port in firewall (before SSH moves, so the new port is never closed)
        echo "Opening port $NEW_SSH_PORT in firewall..."
        ufw allow "$NEW_SSH_PORT/tcp" || return 1

        # A config that sshd rejects must never be restarted into
        sshd -t || return 1

        echo "Restarting SSH service..."
        systemctl restart sshd || return 1
    }
    # Returns 0 when SSH moved. On any failure it puts the config and the firewall back and returns 1.
    change_ssh_port() {
        apply_ssh_port && return 0
        echo ""
        echo "ERROR: The SSH port change failed. Putting SSH back the way it was..."
        if [ -f /etc/ssh/sshd_config.backup ]; then
            cp -f /etc/ssh/sshd_config.backup /etc/ssh/sshd_config
        fi
        ufw delete allow "$NEW_SSH_PORT/tcp" > /dev/null 2>&1 || true
        systemctl restart sshd || true
        echo "✓ SSH is still on port 22. Nothing else was changed. The rest of this script goes on."
        echo ""
        return 1
    }
    # <<< ssh-port
    SSH_APPLIED=1
    change_ssh_port || SSH_APPLIED=0

    if [ "$SSH_APPLIED" = "1" ]; then
    echo ""
    echo "=========================================="
    echo "⚠️  CRITICAL - TEST NEW SSH PORT NOW!"
    echo "=========================================="
    echo ""
    echo "DO NOT CLOSE THIS WINDOW!"
    echo ""
    echo "1. Open a NEW terminal window"
    echo "2. Run this command to test:"
    echo ""
    echo "   ssh -p $NEW_SSH_PORT root@$(hostname -I | awk '{print $1}')"
    echo ""
    echo "3. Verify you can connect successfully"
    echo ""
    
    read -p "Have you successfully connected on port $NEW_SSH_PORT? (y/n): " SSH_TEST_SUCCESS
    
    if [[ $SSH_TEST_SUCCESS =~ ^[Yy]$ ]]; then
        echo ""
        echo "Closing old SSH port 22..."
        ufw delete allow 22/tcp 
        
        echo ""
        echo "✓ SSH port changed to $NEW_SSH_PORT"
        echo "✓ Old port 22 closed"
        echo ""
        echo "⚠️  IMPORTANT: Always use -p $NEW_SSH_PORT when connecting:"
        echo "   ssh -p $NEW_SSH_PORT root@YOUR-IP"
        echo "   sftp -P $NEW_SSH_PORT root@YOUR-IP"
        echo ""
    else
        echo ""
        echo "Reverting SSH configuration..."
        mv /etc/ssh/sshd_config.backup /etc/ssh/sshd_config
        systemctl restart sshd
        ufw delete allow $NEW_SSH_PORT/tcp 
        
        echo ""
        echo "✓ SSH configuration reverted to port 22"
        echo ""
    fi
    fi
else
    echo "Skipping SSH port reconfiguration"
fi

echo ""
echo "=========================================="
echo "Step 17: Alert Configuration"
echo "=========================================="
echo ""
echo "Enter contact information for alerts:"
echo ""

# Email addresses (multiple)
ALERT_EMAILS=()
while true; do
    if [ ${#ALERT_EMAILS[@]} -eq 0 ]; then
        echo "Email address for alerts:"
    else
        echo ""
        echo "Current email addresses: ${ALERT_EMAILS[*]}"
        echo ""
        read -p "Add another email address? (y/n): " ADD_MORE
        if [[ ! $ADD_MORE =~ ^[Yy]$ ]]; then
            break
        fi
    fi
    
    while true; do
        read -p 'Email address: ' EMAIL
        read -p 'Confirm email address: ' EMAIL_CONFIRM
        
        if [ "$EMAIL" = "$EMAIL_CONFIRM" ]; then
            ALERT_EMAILS+=("$EMAIL")
            break
        else
            echo "ERROR: Email addresses do not match. Please try again."
            echo ""
        fi
    done
done

# Combine emails into space-separated list for mail command
ALERT_EMAIL=$(IFS=' '; echo "${ALERT_EMAILS[*]}")

echo ""
echo "SMS Alert Configuration:"

# Phone numbers (multiple)
ALERT_SMS_LIST=()
while true; do
    if [ ${#ALERT_SMS_LIST[@]} -eq 0 ]; then
        read -p "Add SMS alerts? (y/n): " ADD_SMS
        if [[ ! $ADD_SMS =~ ^[Yy]$ ]]; then
            break
        fi
    else
        echo ""
        echo "Current SMS numbers: ${#ALERT_SMS_LIST[@]} configured"
        echo ""
        read -p "Add another phone number? (y/n): " ADD_MORE
        if [[ ! $ADD_MORE =~ ^[Yy]$ ]]; then
            break
        fi
    fi
    
    echo ""
    echo "Select carrier for this number:"
    echo "  1) Verizon"
    echo "  2) T-Mobile"
    echo "  3) Sprint"
    echo ""
    echo "Note: AT&T/FirstNet shut down email-to-SMS gateways in June 2025"
    echo "      AT&T users: Use email alerts with Gmail filters or notification apps"
    echo ""
    read -p 'Select carrier (1-3): ' CARRIER_CHOICE
    
    while true; do
        read -p 'Enter 10-digit phone number (e.g., 5551234567): ' PHONE_NUMBER
        read -p 'Confirm phone number: ' PHONE_NUMBER_CONFIRM
        
        if [ "$PHONE_NUMBER" = "$PHONE_NUMBER_CONFIRM" ]; then
            break
        else
            echo "ERROR: Phone numbers do not match. Please try again."
            echo ""
        fi
    done
    
    case $CARRIER_CHOICE in
        1)
            SMS_ADDRESS="${PHONE_NUMBER}@vtext.com"
            echo "  Added: $PHONE_NUMBER (Verizon)"
            ;;
        2)
            SMS_ADDRESS="${PHONE_NUMBER}@tmomail.net"
            echo "  Added: $PHONE_NUMBER (T-Mobile)"
            ;;
        3)
            SMS_ADDRESS="${PHONE_NUMBER}@messaging.sprintpcs.com"
            echo "  Added: $PHONE_NUMBER (Sprint)"
            ;;
        *)
            echo "Invalid choice, skipping this number"
            continue
            ;;
    esac
    
    ALERT_SMS_LIST+=("$SMS_ADDRESS")
done

# Combine SMS addresses into space-separated list for mail command
ALERT_SMS=$(IFS=' '; echo "${ALERT_SMS_LIST[*]}")

if [ -z "$ALERT_EMAIL" ]; then
    echo "ERROR: At least one email address is required"
    exit 1
fi

echo ""
echo "=========================================="
echo "Alert Configuration Summary"
echo "=========================================="
echo "Email addresses (${#ALERT_EMAILS[@]}):"
for email in "${ALERT_EMAILS[@]}"; do
    echo "  - $email"
done

if [ -n "$ALERT_SMS" ]; then
    echo ""
    echo "SMS numbers (${#ALERT_SMS_LIST[@]}):"
    for sms in "${ALERT_SMS_LIST[@]}"; do
        echo "  - $sms"
    done
fi
echo ""

echo "=========================================="
echo "Step 17: Configure Email Sending"
echo "=========================================="
echo ""
echo "Choose email sending method:"
echo "  1) Custom SMTP relay (Mailgun, SendGrid, internal server, etc.)"
echo "  2) Gmail SMTP relay (simplified setup)"
echo ""
read -p 'Select option (1-2): ' EMAIL_METHOD

# Stops with a clear word on what is and is not done. The SSH step is finished before this point, so SSH and the firewall
# are in one settled state (moved and 22 closed, or never moved). Nothing from step 2 on has run yet.
email_setup_failed() {
    local ssh_port
    ssh_port=$(awk '/^Port /{print $2; exit}' /etc/ssh/sshd_config 2>/dev/null)
    echo ""
    echo "ERROR: Email alerts could not be set up: $1"
    echo ""
    echo "What is done:  the SSH step (SSH listens on port ${ssh_port:-22}; the firewall was left as the SSH step set it)."
    echo "What is not:   the guard dogs, swap, monitoring and alerts. Nothing else was changed."
    echo "Next:          fix the problem above, then run this script again."
    exit 1
}

# Unified postfix configuration function
configure_postfix_relay() {
    local SMTP_HOST="$1"
    local SMTP_PORT="$2"
    local SMTP_USER="$3"
    local SMTP_PASS="$4"
    local FROM_ADDR="$5"
    local ENCRYPTION_MODE="$6"   # STARTTLS | SMTPS | NONE
    local TLS_VERIFY="$7"        # yes | no
    local AUTH_REQUIRED="$8"     # yes | no

    # Install postfix + mail utilities. With set -e a failed install used to end the script with no word on what was done
    # and what was not (ops #1321).
    if ! apt install -y postfix mailutils; then
        email_setup_failed "postfix and mailutils could not be installed (check that apt works: sudo apt update)"
    fi

    # SASL modules only needed if auth is used
    if [ "$AUTH_REQUIRED" = "yes" ]; then
        if ! apt install -y libsasl2-modules; then
            email_setup_failed "libsasl2-modules could not be installed (check that apt works: sudo apt update)"
        fi
    fi

    # Relayhost
    postconf -e "relayhost = [${SMTP_HOST}]:${SMTP_PORT}"

    # TLS settings
    case "$ENCRYPTION_MODE" in
        STARTTLS)
            postconf -e "smtp_use_tls = yes"
            postconf -e "smtp_tls_wrappermode = no"
            ;;
        SMTPS)
            # Implicit TLS (usually port 465)
            postconf -e "smtp_use_tls = yes"
            postconf -e "smtp_tls_wrappermode = yes"
            ;;
        NONE)
            postconf -e "smtp_use_tls = no"
            postconf -e "smtp_tls_wrappermode = no"
            ;;
        *)
            echo "ERROR: Invalid encryption mode: $ENCRYPTION_MODE"
            exit 1
            ;;
    esac

    # TLS verification toggle (Postfix client-side)
    # - "verify" requires a valid cert chain
    # - "encrypt" encrypts but does NOT require cert verification
    if [ "$ENCRYPTION_MODE" != "NONE" ]; then
        if [ "$TLS_VERIFY" = "yes" ]; then
            postconf -e "smtp_tls_security_level = verify"
            postconf -e "smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt"
        else
            postconf -e "smtp_tls_security_level = encrypt"
        fi
    else
        postconf -e "smtp_tls_security_level = none"
    fi

    # SASL auth
    if [ "$AUTH_REQUIRED" = "yes" ]; then
        # umask first, so the file never exists with a wider mode than 600
        ( umask 077; echo "[${SMTP_HOST}]:${SMTP_PORT} ${SMTP_USER}:${SMTP_PASS}" > /etc/postfix/sasl_passwd )
        chmod 600 /etc/postfix/sasl_passwd
        postmap /etc/postfix/sasl_passwd

        postconf -e "smtp_sasl_auth_enable = yes"
        postconf -e "smtp_sasl_security_options = noanonymous"
        postconf -e "smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd"
    else
        # Ensure auth isn't half-enabled from a previous run
        postconf -e "smtp_sasl_auth_enable = no"
    fi

    # Friendly From: rewriting
    postconf -e "smtp_generic_maps = hash:/etc/postfix/generic"
    cat > /etc/postfix/generic << EOF
root@$(hostname) TAK Guard Dog <${FROM_ADDR}>
@$(hostname) TAK Guard Dog <${FROM_ADDR}>
EOF
    postmap /etc/postfix/generic

    postconf -e "smtp_header_checks = regexp:/etc/postfix/header_checks"
    cat > /etc/postfix/header_checks << EOFHEADER
/^From:.*root@/ REPLACE From: TAK Guard Dog <${FROM_ADDR}>
EOFHEADER

    systemctl enable postfix
    systemctl restart postfix

    echo "✓ Postfix relay configured:"
    echo "  Relay: ${SMTP_HOST}:${SMTP_PORT}"
    echo "  Encryption: ${ENCRYPTION_MODE}"
    echo "  TLS Verify: ${TLS_VERIFY}"
    echo "  Auth: ${AUTH_REQUIRED}"
    echo "  From: TAK Guard Dog <${FROM_ADDR}>"
}

if [ "$EMAIL_METHOD" = "1" ]; then
    echo ""
    echo "=========================================="
    echo "Custom SMTP Relay Configuration"
    echo "=========================================="
    echo ""

    read -p 'SMTP server hostname (e.g., smtp.mailgun.org): ' SMTP_HOST

    while true; do
        read -p 'SMTP port (e.g., 587 for STARTTLS, 465 for SMTPS): ' SMTP_PORT
        if [[ "$SMTP_PORT" =~ ^[0-9]+$ ]] && [ "$SMTP_PORT" -ge 1 ] && [ "$SMTP_PORT" -le 65535 ]; then
            break
        else
            echo "ERROR: Port must be a number from 1-65535"
        fi
    done

    echo ""
    echo "Encryption mode:"
    echo "  1) STARTTLS (recommended; usually port 587)"
    echo "  2) SMTPS (implicit TLS; usually port 465)"
    echo "  3) NONE (not recommended)"
    read -p 'Select option (1-3): ' ENC_CHOICE

    case "$ENC_CHOICE" in
        1) ENCRYPTION_MODE="STARTTLS" ;;
        2) ENCRYPTION_MODE="SMTPS" ;;
        3) ENCRYPTION_MODE="NONE" ;;
        *) echo "Invalid choice"; exit 1 ;;
    esac

    if [ "$ENCRYPTION_MODE" = "NONE" ]; then
        echo ""
        echo "WARNING: with no encryption, every alert mail, and the SMTP user name and password, cross the network in clear text."
        echo "         Anyone on the path can read them. Use STARTTLS or SMTPS unless the SMTP server is on this machine or a private network."
        read -r -p "Type YES to continue with no encryption, or press Enter to stop: " NO_TLS_OK
        if [ "$NO_TLS_OK" != "YES" ]; then
            echo "Cancelled. Run the script again and choose STARTTLS or SMTPS."
            exit 1
        fi
    fi

    read -p 'Require TLS certificate verification? (y/n): ' TLS_VERIFY_CHOICE
    if [[ "$TLS_VERIFY_CHOICE" =~ ^[Yy]$ ]]; then
        TLS_VERIFY="yes"
    else
        TLS_VERIFY="no"
    fi

    read -p 'Does this SMTP server require authentication? (y/n): ' AUTH_CHOICE
    if [[ "$AUTH_CHOICE" =~ ^[Yy]$ ]]; then
        AUTH_REQUIRED="yes"

        read -p 'SMTP username: ' SMTP_USER
        read -s -p 'SMTP password (input hidden): ' SMTP_PASS
        echo ""
    else
        AUTH_REQUIRED="no"
        SMTP_USER=""
        SMTP_PASS=""
    fi

    echo ""
    echo "From address:"
    echo "  1) Use first alert email (${ALERT_EMAILS[0]})"
    echo "  2) Enter a custom From address"
    read -p 'Select option (1-2): ' FROM_CHOICE

    if [ "$FROM_CHOICE" = "2" ]; then
        while true; do
            read -p 'From email address: ' FROM_ADDR
            read -p 'Confirm From email address: ' FROM_ADDR_CONFIRM
            if [ "$FROM_ADDR" = "$FROM_ADDR_CONFIRM" ]; then
                break
            else
                echo "ERROR: From addresses do not match. Please try again."
            fi
        done
    else
        FROM_ADDR="${ALERT_EMAILS[0]}"
    fi

    configure_postfix_relay "$SMTP_HOST" "$SMTP_PORT" "$SMTP_USER" "$SMTP_PASS" "$FROM_ADDR" "$ENCRYPTION_MODE" "$TLS_VERIFY" "$AUTH_REQUIRED"

elif [ "$EMAIL_METHOD" = "2" ]; then
    echo ""
    echo "=========================================="
    echo "Gmail SMTP Configuration"
    echo "=========================================="
    echo ""
    echo "⚠️  You need a Gmail App Password (NOT your regular password)"
    echo ""
    echo "How to get Gmail App Password:"
    echo "  1. Go to: https://myaccount.google.com/apppasswords"
    echo "  2. Sign in to your Google account"
    echo "  3. Create an app password for 'Mail'"
    echo "  4. Copy the 16-character password (no spaces)"
    echo ""
    echo "OR Google: 'how to create gmail app password'"
    echo "OR Ask an LLM: 'How do I create a Gmail app password for SMTP?'"
    echo ""
    read -p 'Press Enter when you have your Gmail app password ready...'
    echo ""

    while true; do
        read -p 'Gmail address: ' GMAIL_ADDRESS
        read -p 'Confirm Gmail address: ' GMAIL_ADDRESS_CONFIRM
        if [ "$GMAIL_ADDRESS" = "$GMAIL_ADDRESS_CONFIRM" ]; then
            break
        else
            echo "ERROR: Gmail addresses do not match. Please try again."
            echo ""
        fi
    done

    read -r -s -p 'Gmail app password (16 characters with spaces; nothing shows while you type): ' GMAIL_APP_PASSWORD
    echo ""
    GMAIL_APP_PASSWORD=$(echo "$GMAIL_APP_PASSWORD" | tr -d ' ')

    # Call unified function with Gmail defaults
    configure_postfix_relay "smtp.gmail.com" "587" "$GMAIL_ADDRESS" "$GMAIL_APP_PASSWORD" "$GMAIL_ADDRESS" "STARTTLS" "yes" "yes"

else
    echo "Invalid option selected"
    exit 1
fi

echo ""
echo "✓ Mail utilities installed"

echo ""
echo "Sending test alerts to verify configuration..."

# Send test email to each address
TEST_BODY="This is a test alert from your TAK Server hardening setup.

If you received this message, email alerts are working correctly!

Server: $(hostname)
Time: $(date -u '+%Y-%m-%d %H:%M:%S UTC')

No action required - this is just a configuration test.
"

for email in "${ALERT_EMAILS[@]}"; do
    echo -e "$TEST_BODY" | mail -s "TAK Server Hardening - Test Alert" "$email"
    echo "  ✓ Test email sent to: $email"
done

# Send test SMS to each number
if [ ${#ALERT_SMS_LIST[@]} -gt 0 ]; then
    SMS_BODY="TAK Server hardening test from $(hostname). If you received this text, SMS alerts are working!"
    for sms in "${ALERT_SMS_LIST[@]}"; do
        echo "$SMS_BODY" | mail -s "TAK Test" "$sms"
        echo "  ✓ Test SMS sent to: $sms"
    done
fi

echo ""
echo "⏳ Waiting for test messages to arrive..."
echo "   Check your email and phone now"
echo ""

# 30 second countdown
for i in {30..1}; do
    printf "\r   Time remaining: %2d seconds" $i
    sleep 1
done
printf "\n"

echo ""
read -p "Did you receive the test email and SMS? (y/n): " -r CONFIRM
if [[ ! $CONFIRM =~ ^[Yy]$ ]]; then
    echo ""
    echo "⚠️  If you didn't receive alerts, check:"
    echo "  - Email spam folder"
    echo "  - Gmail app password is correct"
    echo "  - Phone number and carrier are correct"
    echo ""
    echo "You can test manually later with:"
    echo "  echo 'Test' | mail -s 'Test' $ALERT_EMAIL"
    if [ -n "$ALERT_SMS" ]; then
        echo "  echo 'Test' | mail -s 'Test' $ALERT_SMS"
    fi
    echo ""
    read -p "Press Enter to continue with hardening setup..."
fi

echo "✓ Alert testing complete"

echo ""
echo "=========================================="
echo "Step 17: Configure Systemd Reliability"
echo "=========================================="

# Create systemd override for soft-start and auto-restart
mkdir -p /etc/systemd/system/takserver.service.d/

cat > /etc/systemd/system/takserver.service.d/override.conf << 'EOF'
[Unit]
Wants=network-online.target
After=network-online.target

[Service]
ExecStartPre=/bin/sleep 25
TimeoutStartSec=600
Restart=on-failure
RestartSec=30
EOF

# Enable takserver on boot
systemctl enable takserver
systemctl daemon-reload

echo "✓ Systemd reliability configured"
echo "  - 25 second soft-start delay"
echo "  - Auto-restart on failure"
echo "  - 600 second start timeout"

echo ""
echo "=========================================="
echo "Step 17: Configure 4GB Swap"
echo "=========================================="

# Check if swap already exists
if swapon --show | grep -q '/swapfile'; then
    echo "✓ Swap file already exists, skipping"
else
    echo "Creating 4GB swap file..."
    fallocate -l 4G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    
    # Make swap permanent
    if ! grep -q '/swapfile' /etc/fstab; then
        echo '/swapfile swap swap defaults 0 0' >> /etc/fstab
    fi
    
    echo "✓ 4GB swap configured"
fi

free -h

echo ""
echo "=========================================="
echo "Step 17: TCP Keepalive Tuning"
echo "=========================================="

# Apply TCP keepalive settings to kill dead TLS connections faster
# Some parameters may not exist on all kernels - continue on error
sysctl -w net.ipv4.tcp_user_timeout=300000 2>/dev/null || echo "  (tcp_user_timeout not available on this kernel)"
sysctl -w net.ipv4.tcp_keepalive_time=60
sysctl -w net.ipv4.tcp_keepalive_intvl=10
sysctl -w net.ipv4.tcp_keepalive_probes=5

# Make settings permanent (only add parameters that exist)
cat >> /etc/sysctl.conf << 'EOF'

# TAK Server TCP tuning - kill dead TLS connections faster
EOF

# Only add tcp_user_timeout if it exists
if sysctl net.ipv4.tcp_user_timeout >/dev/null 2>&1; then
    echo "net.ipv4.tcp_user_timeout=300000" >> /etc/sysctl.conf
fi

cat >> /etc/sysctl.conf << 'EOF'
net.ipv4.tcp_keepalive_time=60
net.ipv4.tcp_keepalive_intvl=10
net.ipv4.tcp_keepalive_probes=5
EOF

echo "✓ TCP keepalive tuning applied"
echo "  - Dead connections detected faster"
echo "  - Prevents socket exhaustion from misbehaving clients"

echo ""
echo "=========================================="
echo "Step 17: Create Guard Dog Directory Structure"
echo "=========================================="

mkdir -p /opt/tak-guarddog
mkdir -p /var/lib/takguard
mkdir -p /var/log/takguard

echo "✓ Guard Dog directories created"

echo ""
echo "=========================================="
echo "Step 17: Port 8089 Health Guard Dog"
echo "=========================================="

cat > /opt/tak-guarddog/tak-8089-watch.sh << 'EOFWATCH'
#!/bin/bash

STATE_DIR="/var/lib/takguard"
FAIL_FILE="$STATE_DIR/8089.failcount"
COOLDOWN_FILE="$STATE_DIR/last_restart"
REASON_FILE="$STATE_DIR/restart_reason"
LAST_RESTART_FILE="$STATE_DIR/last_restart_time"
RESTART_LOCK="$STATE_DIR/restart.lock"

PORT=8089
MAX_FAILS=3
COOLDOWN_SECS=900
MIN_UPTIME_SECS=900

mkdir -p "$STATE_DIR"

# Don't run during first 15 minutes after boot
UPTIME_SECS=$(awk '{print int($1)}' /proc/uptime)
if [ "$UPTIME_SECS" -lt "$MIN_UPTIME_SECS" ]; then
  exit 0
fi

# Check if we're in grace period (15 minutes after any restart)
if [ -f "$LAST_RESTART_FILE" ]; then
  LAST_RESTART=$(cat "$LAST_RESTART_FILE")
  CURRENT_TIME=$(date +%s)
  TIME_SINCE_RESTART=$((CURRENT_TIME - LAST_RESTART))
  
  # 900 seconds = 15 minutes
  if [ $TIME_SINCE_RESTART -lt 900 ]; then
    # Still in grace period, skip check
    exit 0
  fi
fi

# Only run if takserver is active
systemctl is-active --quiet takserver || exit 0

# Check if another monitor is already restarting
if [ -f "$RESTART_LOCK" ]; then
  exit 0
fi

# Check if port 8089 is listening and accepting connections
LQ_LINE=$(ss -ltn "sport = :$PORT" | awk 'NR==2')

LISTEN_OK=false
BACKLOG_BAD=false

if echo "$LQ_LINE" | grep -q LISTEN; then
  LISTEN_OK=true
  RECVQ=$(echo "$LQ_LINE" | awk '{print $2}')
  SENDQ=$(echo "$LQ_LINE" | awk '{print $3}')

  # Check if listen backlog is saturated
  if [ -n "$RECVQ" ] && [ -n "$SENDQ" ] && [ "$SENDQ" -gt 0 ] && [ "$RECVQ" -ge $((SENDQ-5)) ]; then
    BACKLOG_BAD=true
  fi
fi

# If healthy, reset fail counter
if $LISTEN_OK && ! $BACKLOG_BAD; then
  echo 0 > "$FAIL_FILE"
  exit 0
fi

# Increment fail counter
FAILS=0
[ -f "$FAIL_FILE" ] && FAILS=$(cat "$FAIL_FILE")
FAILS=$((FAILS+1))
echo "$FAILS" > "$FAIL_FILE"

# Need 3 consecutive failures
if [ "$FAILS" -lt "$MAX_FAILS" ]; then
  exit 0
fi

# Check cooldown period (15 minutes between restarts)
NOW=$(date +%s)
LAST=0
[ -f "$COOLDOWN_FILE" ] && LAST=$(cat "$COOLDOWN_FILE")
if [ $((NOW - LAST)) -lt "$COOLDOWN_SECS" ]; then
  exit 0
fi

# Log and alert
logger -t takguard "8089 unhealthy for $FAILS checks; restarting takserver"

echo "$NOW" > "$COOLDOWN_FILE"
echo 0 > "$FAIL_FILE"
echo "guard dog_8089" > "$REASON_FILE"

# Detailed logging
LOGDIR="/var/log/takguard"
LOGFILE="$LOGDIR/restarts.log"
mkdir -p "$LOGDIR"

TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
LOAD="$(cut -d' ' -f1-3 /proc/loadavg)"
MEMFREE="$(free -h | awk '/Mem:/ {print $4}')"
MSGPID="$(ps -ef | grep takserver.war | grep messaging | grep -v grep | awk '{print $2}' | head -n1)"

echo "$TS | restart | 8089 unhealthy | load=$LOAD | mem_free=$MEMFREE | msg_pid=${MSGPID:-na}" >> "$LOGFILE"

# Send alerts
SUBJ="TAK Guard Dog Restart on $(hostname)"
BODY="TAK Server was automatically restarted by the guard dog.

Reason: TCP 8089 unhealthy for $FAILS consecutive checks.
Time (UTC): $TS

System State:
- Load: $LOAD
- Free Memory: $MEMFREE
- Messaging PID before restart: ${MSGPID:-na}

This usually indicates:
- Dead TLS connections accumulating
- Client reconnect loops
- Network issues

Check /var/log/takguard/restarts.log for history.
"

echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
[ -n "ALERT_SMS_PLACEHOLDER" ] && echo -e "$BODY" | mail -s "$SUBJ" "ALERT_SMS_PLACEHOLDER"

# Create restart lock
touch "$RESTART_LOCK"

# Record restart time for grace period
date +%s > "$LAST_RESTART_FILE"

# Restart TAK Server
systemctl restart takserver

# Wait 30 seconds then remove lock
sleep 30
rm -f "$RESTART_LOCK"
EOFWATCH

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-8089-watch.sh
sed -i "s/ALERT_SMS_PLACEHOLDER/$ALERT_SMS/g" /opt/tak-guarddog/tak-8089-watch.sh

chmod +x /opt/tak-guarddog/tak-8089-watch.sh

echo "✓ Port 8089 guard dog created"

# Create systemd service and timer for 8089 guard dog
cat > /etc/systemd/system/tak8089guard.service << 'EOF'
[Unit]
Description=TAK 8089 Health Guard Dog
After=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-8089-watch.sh
EOF

cat > /etc/systemd/system/tak8089guard.timer << 'EOF'
[Unit]
Description=Run TAK 8089 guard dog every 1 minute

[Timer]
OnBootSec=10min
OnUnitActiveSec=1min
Unit=tak8089guard.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable tak8089guard.timer
systemctl start tak8089guard.timer

echo "✓ Port 8089 guard dog timer enabled"

echo ""
echo "=========================================="
echo "Step 17: OOM (Out of Memory) Guard Dog"
echo "=========================================="

cat > /opt/tak-guarddog/tak-oom-watch.sh << 'EOFOOM'
#!/bin/bash

LOGFILE="/opt/tak/logs/takserver-messaging.log"
STATEFILE="/var/run/tak_oom.state"
SERVICE="takserver"

# Check for OutOfMemoryError in logs
if grep -q "OutOfMemoryError: Java heap space" "$LOGFILE"; then
  # Only restart once until log clears
  if [ ! -f "$STATEFILE" ]; then
    touch "$STATEFILE"
    
    TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    LOAD="$(cut -d' ' -f1-3 /proc/loadavg)"
    MEMFREE="$(free -h | awk '/Mem:/ {print $4}')"
    
    # Log event
    echo "$TS | restart | OOM detected | load=$LOAD | mem_free=$MEMFREE" >> /var/log/takguard/restarts.log
    
    # Alert
    SUBJ="TAK OOM Restart on $(hostname)"
    BODY="TAK Server experienced Out of Memory error and was restarted.

Time (UTC): $TS
Load: $LOAD
Free Memory: $MEMFREE

This usually indicates:
- Java heap exhaustion (not system RAM)
- Memory leak in application
- Too many concurrent connections
- Client reconnect loops causing object accumulation

Check /opt/tak/logs/takserver-messaging.log for details.
Consider reviewing Data Retention settings in TAK Server UI.
"

    echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
    [ -n "ALERT_SMS_PLACEHOLDER" ] && echo -e "$BODY" | mail -s "$SUBJ" "ALERT_SMS_PLACEHOLDER"
    
    # Restart service
    systemctl restart $SERVICE
  fi
else
  # Clear state file when log is clean
  rm -f "$STATEFILE"
fi
EOFOOM

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-oom-watch.sh
sed -i "s/ALERT_SMS_PLACEHOLDER/$ALERT_SMS/g" /opt/tak-guarddog/tak-oom-watch.sh

chmod +x /opt/tak-guarddog/tak-oom-watch.sh

echo "✓ OOM guard dog created"

# Create systemd service and timer for OOM guard dog
cat > /etc/systemd/system/takoomguard.service << 'EOF'
[Unit]
Description=TAK OOM Guard Dog
After=takserver.service

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-oom-watch.sh
EOF

cat > /etc/systemd/system/takoomguard.timer << 'EOF'
[Unit]
Description=Run TAK OOM guard dog every 1 minute

[Timer]
OnBootSec=5min
OnUnitActiveSec=1min
Unit=takoomguard.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable takoomguard.timer
systemctl start takoomguard.timer

echo "✓ OOM guard dog timer enabled"

echo ""
echo "=========================================="
echo "Step 17: Disk Space Monitoring"
echo "=========================================="

cat > /opt/tak-guarddog/tak-disk-watch.sh << 'EOFDISK'
#!/bin/bash

ALERT_SENT_FILE="/var/lib/takguard/disk_alert_sent"
ALERT_THRESHOLD=80
CRITICAL_THRESHOLD=90

# Check root filesystem
ROOT_USAGE=$(df / | awk 'NR==2 {print $5}' | sed 's/%//')

# Check /opt/tak/logs
LOGS_USAGE=$(df /opt/tak/logs | awk 'NR==2 {print $5}' | sed 's/%//')

NEED_ALERT=false
ALERT_MSG=""

if [ "$ROOT_USAGE" -ge "$CRITICAL_THRESHOLD" ]; then
  NEED_ALERT=true
  ALERT_MSG="${ALERT_MSG}CRITICAL: Root filesystem at ${ROOT_USAGE}%\n"
elif [ "$ROOT_USAGE" -ge "$ALERT_THRESHOLD" ]; then
  NEED_ALERT=true
  ALERT_MSG="${ALERT_MSG}WARNING: Root filesystem at ${ROOT_USAGE}%\n"
fi

if [ "$LOGS_USAGE" -ge "$CRITICAL_THRESHOLD" ]; then
  NEED_ALERT=true
  ALERT_MSG="${ALERT_MSG}CRITICAL: TAK logs filesystem at ${LOGS_USAGE}%\n"
elif [ "$LOGS_USAGE" -ge "$ALERT_THRESHOLD" ]; then
  NEED_ALERT=true
  ALERT_MSG="${ALERT_MSG}WARNING: TAK logs filesystem at ${LOGS_USAGE}%\n"
fi

if $NEED_ALERT; then
  # Only send alert once per day
  if [ ! -f "$ALERT_SENT_FILE" ] || [ "$(find $ALERT_SENT_FILE -mtime +1)" ]; then
    touch "$ALERT_SENT_FILE"
    
    TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    
    SUBJ="TAK Server Disk Space Alert on $(hostname)"
    BODY="TAK Server disk space is running low.

Time (UTC): $TS

${ALERT_MSG}

Disk Usage Details:
$(df -h /)
$(df -h /opt/tak/logs)

Action Required:
1. Review Data Retention settings in TAK Server web UI
2. Clean up old logs: /opt/tak/logs/
3. Consider increasing disk size if needed

Largest log files:
$(du -h /opt/tak/logs/*.log 2>/dev/null | sort -rh | head -5)
"

    echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
  fi
else
  # Clear alert state when disk usage drops below threshold
  rm -f "$ALERT_SENT_FILE"
fi
EOFDISK

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-disk-watch.sh

chmod +x /opt/tak-guarddog/tak-disk-watch.sh

echo "✓ Disk space monitor created"

# Create systemd service and timer for disk monitoring
cat > /etc/systemd/system/takdiskguard.service << 'EOF'
[Unit]
Description=TAK Disk Space Monitor

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-disk-watch.sh
EOF

cat > /etc/systemd/system/takdiskguard.timer << 'EOF'
[Unit]
Description=Run TAK disk monitor every hour

[Timer]
OnBootSec=30min
OnUnitActiveSec=1h
Unit=takdiskguard.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable takdiskguard.timer

# Prevent false alert on first run
touch /var/lib/takguard/disk_alert_sent

systemctl start takdiskguard.timer

echo "✓ Disk space monitor timer enabled"

echo ""
echo "=========================================="
echo "Step 17: PostgreSQL Connection Monitor"
echo "=========================================="

cat > /opt/tak-guarddog/tak-db-watch.sh << 'EOFDB'
#!/bin/bash

ALERT_SENT_FILE="/var/lib/takguard/db_alert_sent"
LAST_RESTART_FILE="/var/lib/takguard/last_restart_time"

# Check if we're in grace period (15 minutes after any restart)
if [ -f "$LAST_RESTART_FILE" ]; then
  LAST_RESTART=$(cat "$LAST_RESTART_FILE")
  CURRENT_TIME=$(date +%s)
  TIME_SINCE_RESTART=$((CURRENT_TIME - LAST_RESTART))
  
  # 900 seconds = 15 minutes
  if [ $TIME_SINCE_RESTART -lt 900 ]; then
    # Still in grace period, skip check
    exit 0
  fi
fi

# Ask PostgreSQL itself, not the postgresql unit. On Ubuntu that unit is a wrapper that stays "active" when the database
# cluster (postgresql@18-main) is stopped or has crashed, so this guard dog never saw a database that was down (ops #1321).
# pg_isready answers 0 only when the server accepts connections.
db_is_up() {
  if command -v pg_isready > /dev/null 2>&1; then
    pg_isready -q
  else
    systemctl is-active --quiet postgresql
  fi
}

# Check if PostgreSQL is running
if ! db_is_up; then
  # Only send alert once per hour
  if [ ! -f "$ALERT_SENT_FILE" ] || [ "$(find $ALERT_SENT_FILE -mmin +60)" ]; then
    touch "$ALERT_SENT_FILE"
    
    TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    
    SUBJ="TAK Server Database Alert on $(hostname)"
    BODY="PostgreSQL service is not running.

Time (UTC): $TS

This will cause:
- TAK Server failure to start
- Data loss
- Service interruption

Check PostgreSQL status:
  pg_lsclusters

Restart PostgreSQL:
  systemctl restart postgresql

Check PostgreSQL logs:
  tail -50 /var/log/postgresql/postgresql-*-main.log
"

    echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
    
    # Attempt to restart PostgreSQL
    systemctl restart postgresql

    # Give the database up to 30 seconds to accept connections before judging the restart
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      db_is_up && break
      sleep 2
    done

    if db_is_up; then
      echo "$(date): PostgreSQL was down, restarted successfully" >> /var/log/takguard/restarts.log
    else
      echo "$(date): PostgreSQL was down, restart FAILED" >> /var/log/takguard/restarts.log
    fi
  fi
else
  # Clear alert state when PostgreSQL is running
  rm -f "$ALERT_SENT_FILE"
fi
EOFDB

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-db-watch.sh

chmod +x /opt/tak-guarddog/tak-db-watch.sh

echo "✓ PostgreSQL monitor created"

# Create systemd service and timer for DB monitoring
cat > /etc/systemd/system/takdbguard.service << 'EOF'
[Unit]
Description=TAK PostgreSQL Connection Monitor

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-db-watch.sh
EOF

cat > /etc/systemd/system/takdbguard.timer << 'EOF'
[Unit]
Description=Run TAK DB monitor every 5 minutes

[Timer]
OnBootSec=15min
OnUnitActiveSec=5min
Unit=takdbguard.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable takdbguard.timer

# Prevent false alert on first run
touch /var/lib/takguard/db_alert_sent

systemctl start takdbguard.timer

echo "✓ PostgreSQL monitor timer enabled"

echo ""
echo "=========================================="
echo "Step 17: Network Connectivity Monitor"
echo "=========================================="

cat > /opt/tak-guarddog/tak-network-watch.sh << 'EOFNET'
#!/bin/bash

ALERT_SENT_FILE="/var/lib/takguard/network_alert_sent"
FAIL_COUNT_FILE="/var/lib/takguard/network_fail_count"

# Try to ping Cloudflare and Google
CLOUDFLARE_UP=false
GOOGLE_UP=false

if ping -c 2 -W 3 1.1.1.1 > /dev/null 2>&1; then
  CLOUDFLARE_UP=true
fi

if ping -c 2 -W 3 8.8.8.8 > /dev/null 2>&1; then
  GOOGLE_UP=true
fi

# If BOTH are down, network is likely down
if [ "$CLOUDFLARE_UP" = false ] && [ "$GOOGLE_UP" = false ]; then
  # Increment fail counter
  if [ -f "$FAIL_COUNT_FILE" ]; then
    FAIL_COUNT=$(cat "$FAIL_COUNT_FILE")
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    FAIL_COUNT=1
  fi
  echo "$FAIL_COUNT" > "$FAIL_COUNT_FILE"
  
  # Only alert after 3 consecutive failures
  if [ "$FAIL_COUNT" -ge 3 ]; then
    # Only send alert once per hour after threshold
    if [ ! -f "$ALERT_SENT_FILE" ] || [ "$(find $ALERT_SENT_FILE -mmin +60)" ]; then
      touch "$ALERT_SENT_FILE"
      
      TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      
      SUBJ="TAK Server Network Alert on $(hostname)"
      BODY="Server cannot reach the internet.

Time (UTC): $TS

Tested:
- Cloudflare DNS (1.1.1.1): FAILED
- Google DNS (8.8.8.8): FAILED

Consecutive failures: $FAIL_COUNT

This may indicate:
- Network interface down
- ISP/VPS provider network issue
- Firewall blocking ICMP
- Routing problem

Check network status:
  ip addr show
  ip route show
  ping -c 3 1.1.1.1

TAK Server may still be functioning for local connections.
"

      echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
      echo "$(date): Network connectivity lost (both Cloudflare and Google unreachable, $FAIL_COUNT failures)" >> /var/log/takguard/restarts.log
    fi
  fi
else
  # Network is working, clear counters
  rm -f "$FAIL_COUNT_FILE"
  rm -f "$ALERT_SENT_FILE"
fi
EOFNET

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-network-watch.sh

chmod +x /opt/tak-guarddog/tak-network-watch.sh

echo "✓ Network monitor created"

# Create systemd service and timer for network monitoring
cat > /etc/systemd/system/taknetguard.service << 'EOF'
[Unit]
Description=TAK Network Connectivity Monitor
After=network.target

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-network-watch.sh
EOF

cat > /etc/systemd/system/taknetguard.timer << 'EOF'
[Unit]
Description=TAK Network Connectivity Monitor Timer
Requires=taknetguard.service

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable taknetguard.timer

# Prevent false alert on first run
touch /var/lib/takguard/network_alert_sent

systemctl start taknetguard.timer

echo "✓ Network monitor timer enabled"

echo ""
echo "=========================================="
echo "Step 17: TAK Server Process Monitor"
echo "=========================================="

cat > /opt/tak-guarddog/tak-process-watch.sh << 'EOFPROC'
#!/bin/bash

ALERT_SENT_FILE="/var/lib/takguard/process_alert_sent"
FAIL_COUNT_FILE="/var/lib/takguard/process_fail_count"
LAST_RESTART_FILE="/var/lib/takguard/last_restart_time"
RESTART_LOCK="/var/lib/takguard/restart.lock"

# Check if TAK Server service is running
if ! systemctl is-active --quiet takserver; then
  # Service is down, other guard dogs will handle this
  rm -f "$FAIL_COUNT_FILE"
  exit 0
fi

# Check if we're in grace period (15 minutes after any restart)
if [ -f "$LAST_RESTART_FILE" ]; then
  LAST_RESTART=$(cat "$LAST_RESTART_FILE")
  CURRENT_TIME=$(date +%s)
  TIME_SINCE_RESTART=$((CURRENT_TIME - LAST_RESTART))
  
  # 900 seconds = 15 minutes
  if [ $TIME_SINCE_RESTART -lt 900 ]; then
    # Still in grace period, skip check
    exit 0
  fi
fi

# Check for all 5 expected TAK Server processes with correct detection
MISSING_PROCESSES=()

# Check messaging (spring.profiles.active=messaging)
if ! pgrep -f "spring.profiles.active=messaging" > /dev/null; then
  MISSING_PROCESSES+=("messaging")
fi

# Check api (spring.profiles.active=api)
if ! pgrep -f "spring.profiles.active=api" > /dev/null; then
  MISSING_PROCESSES+=("api")
fi

# Check config (spring.profiles.active=config)
if ! pgrep -f "spring.profiles.active=config" > /dev/null; then
  MISSING_PROCESSES+=("config")
fi

# Check plugins (takserver-pm.jar)
if ! pgrep -f "takserver-pm.jar" > /dev/null; then
  MISSING_PROCESSES+=("plugins")
fi

# Check retention (takserver-retention.jar)
if ! pgrep -f "takserver-retention.jar" > /dev/null; then
  MISSING_PROCESSES+=("retention")
fi

# If any processes are missing
if [ ${#MISSING_PROCESSES[@]} -gt 0 ]; then
  # Increment fail counter
  if [ -f "$FAIL_COUNT_FILE" ]; then
    FAIL_COUNT=$(cat "$FAIL_COUNT_FILE")
    FAIL_COUNT=$((FAIL_COUNT + 1))
  else
    FAIL_COUNT=1
  fi
  echo "$FAIL_COUNT" > "$FAIL_COUNT_FILE"
  
  # Only alert and restart after 3 consecutive failures
  if [ "$FAIL_COUNT" -ge 3 ]; then
    # Check if another monitor is already restarting (lock file check)
    if [ -f "$RESTART_LOCK" ]; then
      # Another monitor is handling restart, skip
      exit 0
    fi
    
    # Only send alert once per hour after threshold
    if [ ! -f "$ALERT_SENT_FILE" ] || [ "$(find $ALERT_SENT_FILE -mmin +60)" ]; then
      touch "$ALERT_SENT_FILE"
      
      TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
      MISSING_LIST=$(IFS=,; echo "${MISSING_PROCESSES[*]}")
      
      SUBJ="TAK Server Process Alert on $(hostname)"
      BODY="TAK Server processes are missing - RESTARTING.

Time (UTC): $TS

Service Status: Running (but incomplete)
Missing Processes: $MISSING_LIST
Consecutive failures: $FAIL_COUNT

Expected 5 processes:
- messaging (client connections)
- api (web interface)
- config (configuration)
- plugins (plugin manager)
- retention (data cleanup)

This indicates a partial failure. TAK Server may appear running
but some functionality is broken.

Action taken: Restarting TAK Server

Check logs after restart:
  tail -100 /opt/tak/logs/takserver-messaging.log
  tail -100 /opt/tak/logs/takserver-api.log
"

      echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
      echo "$(date): TAK Server missing processes: $MISSING_LIST ($FAIL_COUNT failures) - restarting" >> /var/log/takguard/restarts.log
      
      # Create restart lock
      touch "$RESTART_LOCK"
      
      # Record restart time for grace period
      date +%s > "$LAST_RESTART_FILE"
      
      # Restart TAK Server
      systemctl restart takserver
      
      # Wait 30 seconds then remove lock
      sleep 30
      rm -f "$RESTART_LOCK"
      
      # Reset fail counter after restart
      rm -f "$FAIL_COUNT_FILE"
    fi
  fi
else
  # All processes running, clear counters
  rm -f "$FAIL_COUNT_FILE"
  rm -f "$ALERT_SENT_FILE"
fi
EOFPROC

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-process-watch.sh

chmod +x /opt/tak-guarddog/tak-process-watch.sh

echo "✓ Process monitor created"

# Create systemd service and timer for process monitoring
cat > /etc/systemd/system/takprocessguard.service << 'EOF'
[Unit]
Description=TAK Server Process Monitor
After=network.target takserver.service

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-process-watch.sh
EOF

cat > /etc/systemd/system/takprocessguard.timer << 'EOF'
[Unit]
Description=TAK Server Process Monitor Timer
Requires=takprocessguard.service

[Timer]
OnBootSec=3min
OnUnitActiveSec=1min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable takprocessguard.timer

# Prevent false alert on first run
touch /var/lib/takguard/process_alert_sent

systemctl start takprocessguard.timer

echo "✓ Process monitor timer enabled"

echo ""
echo "=========================================="
echo "Step 17: Let's Encrypt Certificate Monitor"
echo "=========================================="

cat > /opt/tak-guarddog/tak-cert-watch.sh << 'EOFCERT'
#!/bin/bash

ALERT_SENT_FILE="/var/lib/takguard/cert_alert_sent"

# Check if Let's Encrypt cert exists
if [ -f "/opt/tak/certs/files/takserver-le.jks" ]; then
  # Extract cert from JKS
  # A new name each run, made by mktemp (owner-only), in a root-only folder, so no other user can plant a file or link there.
  TEMP_CERT=$(mktemp /var/lib/takguard/cert-watch.XXXXXX) || exit 1
  trap 'rm -f "$TEMP_CERT"' EXIT
  keytool -exportcert -keystore /opt/tak/certs/files/takserver-le.jks -storepass atakatak -alias takserver -rfc > "$TEMP_CERT" 2>/dev/null
  
  if [ -f "$TEMP_CERT" ]; then
    # Check expiration
    EXPIRY_DATE=$(openssl x509 -enddate -noout -in "$TEMP_CERT" | cut -d= -f2)
    EXPIRY_EPOCH=$(date -d "$EXPIRY_DATE" +%s)
    NOW_EPOCH=$(date +%s)
    DAYS_LEFT=$(( (EXPIRY_EPOCH - NOW_EPOCH) / 86400 ))
    
    rm -f "$TEMP_CERT"
    
    # Alert if less than 40 days remaining
    if [ "$DAYS_LEFT" -lt 40 ]; then
      # Only send alert once per week
      if [ ! -f "$ALERT_SENT_FILE" ] || [ "$(find $ALERT_SENT_FILE -mtime +7)" ]; then
        touch "$ALERT_SENT_FILE"
        
        TS="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        
        SUBJ="TAK Server Certificate Expiring on $(hostname)"
        BODY="TAK Server Let's Encrypt certificate will expire soon.

Time (UTC): $TS
Days Remaining: $DAYS_LEFT
Expires: $EXPIRY_DATE

Action Required:
1. Verify auto-renewal is working:
   systemctl status takserver-cert-renewal.timer

2. Check renewal log:
   cat /var/log/takserver-cert-renewal.log

3. Manual renewal if needed:
   sudo /usr/local/sbin/takserver-renew-letsencrypt.sh

If renewal fails, clients will be unable to connect after expiration.
"

        echo -e "$BODY" | mail -s "$SUBJ" "ALERT_EMAIL_PLACEHOLDER"
      fi
    else
      # Clear alert state when cert has plenty of time
      rm -f "$ALERT_SENT_FILE"
    fi
  fi
fi
EOFCERT

# Replace placeholders
sed -i "s/ALERT_EMAIL_PLACEHOLDER/$ALERT_EMAIL/g" /opt/tak-guarddog/tak-cert-watch.sh

chmod +x /opt/tak-guarddog/tak-cert-watch.sh

echo "✓ Certificate expiry monitor created"

# Create systemd service and timer for cert monitoring
cat > /etc/systemd/system/takcertguard.service << 'EOF'
[Unit]
Description=TAK Certificate Expiry Monitor

[Service]
Type=oneshot
ExecStart=/opt/tak-guarddog/tak-cert-watch.sh
EOF

cat > /etc/systemd/system/takcertguard.timer << 'EOF'
[Unit]
Description=Run TAK cert monitor daily

[Timer]
OnBootSec=1h
OnUnitActiveSec=1d
Unit=takcertguard.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable takcertguard.timer

# Prevent false alert on first run  
touch /var/lib/takguard/cert_alert_sent

systemctl start takcertguard.timer

echo "✓ Certificate expiry monitor timer enabled"

echo ""
echo "=========================================="
echo "Step 17: Health Check Endpoint for UptimeRobot"
echo "=========================================="

cat > /opt/tak-guarddog/tak-health-endpoint.py << 'EOFHEALTH'
#!/usr/bin/env python3
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import subprocess

class HealthHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass  # Suppress logging
    
    def check_health(self):
        # Check TAK Server health
        healthy = True
        
        # Check systemd status
        result = subprocess.run(['systemctl', 'is-active', 'takserver'], capture_output=True)
        if result.returncode != 0:
            healthy = False
        
        # Check port 8089
        result = subprocess.run(['ss', '-ltn', 'sport = :8089'], capture_output=True, text=True)
        if 'LISTEN' not in result.stdout:
            healthy = False
        
        # Check messaging process
        result = subprocess.run(['pgrep', '-f', 'spring.profiles.active=messaging'], capture_output=True)
        if result.returncode != 0:
            healthy = False
        
        # Check API process
        result = subprocess.run(['pgrep', '-f', 'spring.profiles.active=api'], capture_output=True)
        if result.returncode != 0:
            healthy = False
        
        return healthy
    
    def do_HEAD(self):
        # Handle HEAD requests (UptimeRobot uses HEAD)
        if self.path == '/health':
            healthy = self.check_health()
            if healthy:
                self.send_response(200)
                self.send_header('Content-type', 'text/plain')
                self.send_header('Content-Length', '21')
                self.end_headers()
            else:
                self.send_response(503)
                self.send_header('Content-type', 'text/plain')
                self.send_header('Content-Length', '23')
                self.end_headers()
        else:
            self.send_response(404)
            self.send_header('Content-type', 'text/plain')
            self.end_headers()
    
    def do_GET(self):
        if self.path == '/health':
            healthy = self.check_health()
            if healthy:
                self.send_response(200)
                self.send_header('Content-type', 'text/plain')
                self.end_headers()
                self.wfile.write(b'TAK Server: Healthy\n')
            else:
                self.send_response(503)
                self.send_header('Content-type', 'text/plain')
                self.end_headers()
                self.wfile.write(b'TAK Server: Unhealthy\n')
        else:
            self.send_response(404)
            self.send_header('Content-type', 'text/plain')
            self.end_headers()
            self.wfile.write(b'Not Found\n')

if __name__ == '__main__':
    # The address comes from tak-health.service. The default is this machine only.
    server = HTTPServer((os.environ.get('TAK_HEALTH_BIND', '127.0.0.1'), 8080), HealthHandler)
    server.serve_forever()
EOFHEALTH

chmod 755 /opt/tak-guarddog/tak-health-endpoint.py
# The service runs as nobody: it must be able to open the folder (traverse only, nobody cannot list it)
chmod o+x /opt/tak-guarddog

echo "✓ Health check endpoint script created"

# The health check listens on this machine only, unless the operator wants an outside monitor (UptimeRobot and similar)
# to reach it. Only then does it listen on every address and does ufw open port 8080. Set TAK_HEALTH_PUBLIC=yes or no to
# skip the question (for an unattended run). No answer means no.
# BEGIN health_public
HEALTH_PUBLIC="${TAK_HEALTH_PUBLIC:-}"
if [ -z "$HEALTH_PUBLIC" ]; then
    echo ""
    echo "The health check answers 'TAK Server: Healthy' or 'Unhealthy' on port 8080."
    echo "An outside monitor (for example UptimeRobot) can only reach it if port 8080 is open to the internet."
    read -r -p "Open port 8080 so an outside monitor can reach the health check? [y/N]: " HEALTH_PUBLIC || HEALTH_PUBLIC=""
fi
case "$HEALTH_PUBLIC" in
    y|Y|yes|YES|Yes) HEALTH_PUBLIC=yes; HEALTH_BIND="0.0.0.0" ;;
    *)               HEALTH_PUBLIC=no;  HEALTH_BIND="127.0.0.1" ;;
esac
# END health_public

# Create systemd service for health endpoint. It runs as an account with no privileges: the checks only read.
cat > /etc/systemd/system/tak-health.service << EOF
[Unit]
Description=TAK Server Health Check Endpoint
After=network.target takserver.service

[Service]
Type=simple
User=nobody
Environment=TAK_HEALTH_BIND=${HEALTH_BIND}
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ExecStart=/usr/bin/python3 /opt/tak-guarddog/tak-health-endpoint.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable tak-health.service
systemctl restart tak-health.service

if [ "$HEALTH_PUBLIC" = "yes" ]; then
    # Open firewall for health check port
    ufw allow 8080/tcp
    echo "✓ Health check endpoint running on port 8080, open to outside monitors"
    echo "  Configure UptimeRobot: http://YOUR-IP-OR-FQDN:8080/health"
else
    # A rule from an earlier run of this script stays until it is removed
    ufw delete allow 8080/tcp > /dev/null 2>&1 || true
    echo "✓ Health check endpoint running on port 8080, this machine only (port 8080 stays closed)"
    echo "  To let an outside monitor reach it later, run this script again and answer y."
fi
echo "  Test locally: curl http://localhost:8080/health"

echo ""
echo "=========================================="
echo "Step 17: Configure Let's Encrypt Renewal Notifications"
echo "=========================================="

# >>> renewal-job
# Check if Let's Encrypt renewal script exists (from Caddy setup). It runs as root, so its place is /usr/local/sbin,
# where only root can write. An install from an earlier version of the Caddy script has it in /opt/tak: this step
# reads the domain from it, writes the new script in /usr/local/sbin, points the timer at it and removes the old one.
RENEW_SCRIPT=""
if [ -f /usr/local/sbin/takserver-renew-letsencrypt.sh ]; then
    RENEW_SCRIPT=/usr/local/sbin/takserver-renew-letsencrypt.sh
elif [ -f /opt/tak/renew-letsencrypt.sh ] && [ ! -L /opt/tak/renew-letsencrypt.sh ]; then
    RENEW_SCRIPT=/opt/tak/renew-letsencrypt.sh
fi

# Get domain from existing script. The value goes into a script that root runs, so it must be a plain host name.
TAK_DOMAIN=""
if [ -n "$RENEW_SCRIPT" ]; then
    TAK_DOMAIN=$(grep "TAK_DOMAIN=" "$RENEW_SCRIPT" | head -1 | cut -d'"' -f2)
    case "$TAK_DOMAIN" in
        ""|[.-]*|*[!A-Za-z0-9.-]*) TAK_DOMAIN="" ;;
    esac
fi

if [ -n "$RENEW_SCRIPT" ] && [ -z "$TAK_DOMAIN" ]; then
    echo "WARNING: The domain name in $RENEW_SCRIPT is missing or is not a host name."
    echo "         The renewal job was NOT changed. Run the Caddy setup script again to make a new renewal job,"
    echo "         then run this script again to add the notifications."
elif [ -n "$RENEW_SCRIPT" ]; then
    echo "Let's Encrypt renewal script found - adding notifications..."

    # Keep the script as it was, in a folder only root can read. One name per run.
    install -d -m 700 /var/backups/takserver-cert-renewal
    RENEW_BACKUP="/var/backups/takserver-cert-renewal/renew-letsencrypt.sh.backup.$(date +%Y%m%d-%H%M%S)"
    cp -P "$RENEW_SCRIPT" "$RENEW_BACKUP"

    # Replace entire renewal script with error-handling version (mode 700 before any text goes in)
    mkdir -p /usr/local/sbin
    install -m 700 /dev/null /usr/local/sbin/takserver-renew-letsencrypt.sh
    cat > /usr/local/sbin/takserver-renew-letsencrypt.sh << 'EOFRENEWAL'
#!/bin/bash
# TAK Server Let's Encrypt Certificate Renewal via Caddy
# This script runs monthly via systemd timer

TAK_DOMAIN="DOMAIN_PLACEHOLDER"
CERT_DIR="/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$TAK_DOMAIN"
LOG_FILE="/var/log/takserver-cert-renewal.log"

# Stop TAK Server
systemctl stop takserver

# Start Caddy to renew certificate
systemctl start caddy

# Wait for renewal
sleep 60

# Check that Caddy has a usable certificate: both files there, and the certificate not expired. (The file alone is not
# proof: the old certificate is still on disk when a renewal fails, ops #1321.)
if [ ! -f "$CERT_DIR/$TAK_DOMAIN.crt" ] || [ ! -f "$CERT_DIR/$TAK_DOMAIN.key" ] \
    || ! openssl x509 -checkend 0 -noout -in "$CERT_DIR/$TAK_DOMAIN.crt" > /dev/null 2>&1; then
    # FAILURE - Send email + SMS (urgent!)
    FAIL_MSG="TAK Server Let's Encrypt certificate renewal FAILED!

Time (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')
Domain: $TAK_DOMAIN

Certificate file missing or expired after renewal attempt.

Action Required:
1. Check Caddy logs: journalctl -u caddy -n 50
2. Verify DNS is correct: dig $TAK_DOMAIN
3. Manual renewal: sudo /usr/local/sbin/takserver-renew-letsencrypt.sh

TAK Server will continue using old certificate.
"
    
    # Send to all emails
    for email in ALERT_EMAILS_PLACEHOLDER; do
        echo -e "$FAIL_MSG" | mail -s "TAK Certificate Renewal FAILED" "$email"
    done
    
    # Send SMS alerts too (this is urgent!)
    SMS_ADDRESSES="ALERT_SMS_PLACEHOLDER"
    if [ -n "$SMS_ADDRESSES" ]; then
        for sms in $SMS_ADDRESSES; do
            echo "TAK cert renewal FAILED on $TAK_DOMAIN! Check email." | mail -s "TAK Cert FAIL" "$sms"
        done
    fi
    
    echo "$(date): Certificate renewal FAILED" >> "$LOG_FILE"
    
    # Start TAK Server with old certificate
    systemctl start takserver
    exit 1
fi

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

# Build the new keystore beside the old one and swap it in only when it is good (ops #1321).
# The old keystore was removed first, so a failed keytool left TAK Server with no keystore at all.
if ! rebuild_keystore "$CERT_DIR/$TAK_DOMAIN.crt" "$CERT_DIR/$TAK_DOMAIN.key" "$TAK_DOMAIN" /opt/tak/certs/files/takserver-le.jks; then
    FAIL_MSG="TAK Server Let's Encrypt keystore rebuild FAILED!

Time (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')
Domain: $TAK_DOMAIN

The new certificate could not be turned into a TAK Server keystore.
The old keystore was left in place and TAK Server was started with it.

Action Required:
1. Check that Java works: keytool -help
2. Manual renewal: sudo /usr/local/sbin/takserver-renew-letsencrypt.sh
"
    for email in ALERT_EMAILS_PLACEHOLDER; do
        echo -e "$FAIL_MSG" | mail -s "TAK Certificate Renewal FAILED" "$email"
    done
    echo "$(date): Keystore rebuild FAILED, old keystore kept" >> "$LOG_FILE"
    systemctl start takserver
    exit 1
fi

# Stop Caddy
systemctl stop caddy

# Start TAK Server
systemctl start takserver

# SUCCESS - Send email only (no SMS at 3 AM)
SUCCESS_MSG="TAK Server Let's Encrypt certificate was automatically renewed.

Time (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')
Domain: $TAK_DOMAIN
Next renewal: ~30 days

TAK Server was restarted to load the new certificate.
No action required - this is an automated process.
"

for email in ALERT_EMAILS_PLACEHOLDER; do
    echo -e "$SUCCESS_MSG" | mail -s "TAK Server Certificate Renewed" "$email"
done

echo "$(date): Certificate renewed successfully" >> "$LOG_FILE"
EOFRENEWAL
    
    # Replace placeholders
    sed -i "s/DOMAIN_PLACEHOLDER/$TAK_DOMAIN/g" /usr/local/sbin/takserver-renew-letsencrypt.sh
    sed -i "s/ALERT_EMAILS_PLACEHOLDER/${ALERT_EMAILS[*]}/g" /usr/local/sbin/takserver-renew-letsencrypt.sh
    sed -i "s/ALERT_SMS_PLACEHOLDER/${ALERT_SMS_LIST[*]}/g" /usr/local/sbin/takserver-renew-letsencrypt.sh

    # Point the timer's unit at the script in /usr/local/sbin, then remove the copy in TAK Server's folder
    if [ -f /etc/systemd/system/takserver-cert-renewal.service ] \
        && grep -q '^ExecStart=.*/opt/tak/renew-letsencrypt\.sh' /etc/systemd/system/takserver-cert-renewal.service; then
        sed -i 's|^ExecStart=.*/opt/tak/renew-letsencrypt\.sh.*$|ExecStart=/usr/local/sbin/takserver-renew-letsencrypt.sh|' \
            /etc/systemd/system/takserver-cert-renewal.service
        systemctl daemon-reload
    fi
    if [ -e /opt/tak/renew-letsencrypt.sh ] || [ -L /opt/tak/renew-letsencrypt.sh ]; then
        rm -f /opt/tak/renew-letsencrypt.sh || echo "WARNING: Could not remove the old /opt/tak/renew-letsencrypt.sh. Remove it by hand."
    fi

    echo "✓ Let's Encrypt renewal configured:"
    echo "  - Success: Email only (no SMS)"
    echo "  - Failure: Email + SMS alerts"
    echo "  - Renewal script: /usr/local/sbin/takserver-renew-letsencrypt.sh (the one before this run: $RENEW_BACKUP)"
else
    echo "ℹ  Let's Encrypt not configured - skipping renewal notifications"
fi
# <<< renewal-job

echo ""
echo "=========================================="
echo "Step 17: Setup Log Rotation"
echo "=========================================="

cat > /etc/logrotate.d/takserver << 'EOF'
/opt/tak/logs/*.log {
    daily
    missingok
    rotate 14
    compress
    delaycompress
    notifempty
    su tak tak
    create 0644 tak tak
    sharedscripts
    postrotate
        /usr/bin/systemctl reload takserver > /dev/null 2>&1 || true
    endscript
}

/var/log/takguard/*.log {
    weekly
    missingok
    rotate 12
    compress
    delaycompress
    notifempty
    create 0644 root root
}
EOF

echo "✓ Log rotation configured"
echo "  - TAK logs: 14 days retention"
echo "  - Guard Dog logs: 12 weeks retention"

echo ""
echo "=========================================="
echo "Hardening Complete!"
echo "=========================================="
echo ""
echo "TAK Server Hardening Summary:"
echo ""
echo "Reliability:"
echo "  ✓ Soft-start (25 second delay after boot)"
echo "  ✓ Auto-restart on failure"
echo "  ✓ 4GB swap configured"
echo "  ✓ TCP keepalive tuned for dead connections"
echo ""
echo "Active Monitoring:"
echo "  ✓ Port 8089 health guard dog (every 1 min)"
echo "  ✓ OOM detection guard dog (every 1 min)"
echo "  ✓ Disk space monitor (every hour)"
echo "  ✓ PostgreSQL service monitor (every 5 min)"
echo "  ✓ Network connectivity monitor (every 1 min, alerts after 3 failures)"
echo "  ✓ TAK Server process monitor (every 1 min, alerts after 3 failures)"
echo "  ✓ Certificate expiry monitor (daily)"
echo ""
echo "Alerts configured for:"
echo "  Email: $ALERT_EMAIL"
if [ -n "$ALERT_SMS" ]; then
    echo "  SMS: $ALERT_SMS"
fi
echo ""
echo "Guard Dog Logs:"
echo "  Restart history: /var/log/takguard/restarts.log"
echo "  TAK logs: /opt/tak/logs/"
echo ""
echo "Monitor Status:"
echo "  View all timers: systemctl list-timers | grep tak"
echo "  8089 guard dog: systemctl status tak8089guard.timer"
echo "  OOM guard dog: systemctl status takoomguard.timer"
echo "  Disk monitor: systemctl status takdiskguard.timer"
echo "  DB monitor: systemctl status takdbguard.timer"
echo "  Network monitor: systemctl status taknetguard.timer"
echo "  Process monitor: systemctl status takprocessguard.timer"
echo "  Cert monitor: systemctl status takcertguard.timer"
echo "  Disk monitor: systemctl status takdiskguard.timer"
echo "  DB monitor: systemctl status takdbguard.timer"
echo "  Cert monitor: systemctl status takcertguard.timer"
echo ""
echo "Manual Commands:"
echo "  Test 8089 check: /opt/tak-guarddog/tak-8089-watch.sh"
echo "  Test OOM check: /opt/tak-guarddog/tak-oom-watch.sh"
echo "  Test disk check: /opt/tak-guarddog/tak-disk-watch.sh"
echo "  View restart log: cat /var/log/takguard/restarts.log"
echo ""
echo "Next Steps:"
echo "  1. Configure Data Retention in TAK Server UI:"
echo "     - Login to https://YOUR-IP:8443"
echo "     - Click hamburger menu (☰) → Administrative → Data Retention"
echo "     - Set retention policies to prevent disk filling"
echo ""
echo "  2. Test email alerts (send test message):"
echo "     echo 'This is a test alert from TAK Server' | mail -s 'TAK Test Alert' $ALERT_EMAIL"
if [ -n "$ALERT_SMS" ]; then
    echo ""
    echo "  3. Test SMS alerts (send test message):"
    echo "     echo 'TAK SMS test' | mail -s 'TAK Test' $ALERT_SMS"
    echo "     (You should receive a text message within 1-2 minutes)"
fi
echo ""
echo "  4. Verify guard dog timers are running:"
echo "     systemctl list-timers | grep tak"
echo ""
echo "  5. Monitor guard dog activity:"
echo "     tail -f /var/log/takguard/restarts.log"
echo ""
echo "  6. Set up external monitoring with UptimeRobot:"
echo "     - Create account at uptimerobot.com"
echo "     - Add HTTP monitor for http://YOUR-IP-OR-FQDN:8080/health (only if you opened port 8080 at the health check question)"
echo "       (Returns 200 if TAK healthy, 503 if wedged/broken)"
echo "     - Add Ping monitor for YOUR-IP (server alive check)"
echo "     - Configure email/SMS alerts in UptimeRobot"
echo "     Note: Port 8443 cannot be monitored (requires client certificate)"
echo ""
echo "=========================================="
