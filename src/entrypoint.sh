#!/bin/sh
set -e
default_uid=0
default_gid=0
default_unprivileged_user=certbot
default_unprivileged_group=certbot


################################################################################
# Functions
################################################################################

cleanup() {
    echo "Shutdown requested, exiting gracefully..."
    exit 0
}

debug_print() {
    if [ "$DEBUG" = "true" ]; then
        echo "$1"
    fi
}

configure_uid_and_gid() {
    debug_print "Preparing environment for $PUID:$PGID..."

    if id -u "${PUID}" >/dev/null 2>&1; then
        old_user=$(id -nu "${PUID}")
        debug_print "UID ${PUID} already exists for user ${old_user}. Moving to a new UID."
        usermod -u "999${PUID}" "${old_user}"
    fi

    if getent group "${PGID}" >/dev/null 2>&1; then
        old_group=$(getent group "${PGID}" | cut -d: -f1)
        debug_print "GID ${PGID} already exists for group ${old_group}. Moving to a new GID."
        groupmod -g "999${PGID}" "${old_group}"
    fi

    usermod -u "${PUID}" "${default_unprivileged_user}" 2>&1 >/dev/null || echo "Error changing user ID."
    groupmod -g "${PGID}" "${default_unprivileged_user}" 2>&1 >/dev/null || echo "Error changing group ID."

    chown -R "${default_unprivileged_user}:${default_unprivileged_group}" \
        /etc/letsencrypt \
        /var/lib/letsencrypt \
        /var/log/letsencrypt \
        /opt/certbot
}

fix_certbot_permissions() {
    # Permissions must be created after volumes have been mounted; otherwise, windows file system permissions will override
    # the permissions set within the container.
    mkdir -p /etc/letsencrypt/accounts /var/log/letsencrypt /var/lib/letsencrypt
    chmod 755 /etc/letsencrypt /var/lib/letsencrypt
    chmod -R 700 /etc/letsencrypt/accounts
    chmod 700 /var/log/letsencrypt
}

# Workaround https://github.com/microsoft/wsl/issues/12250 by replacing symlinks with direct copies of the files they
# reference.
replace_symlinks() {
    target_dir="$1"

    # Iterate over all items in the directory
    for item in "$target_dir"/*; do
        if [ -L "$item" ]; then
            # If the item is a symlink
            target=$(readlink -f "$item")
            if [ -e "$target" ]; then
                echo "Replacing symlink $item with a copy of $target"
                cp -r "$target" "$item"
            else
                echo "Warning: target $target of symlink $item does not exist"
            fi
        elif [ -d "$item" ]; then
            # If the item is a directory, process it recursively
            replace_symlinks "$item"
        fi
    done
}

is_default_privileges() {
    [ "${PUID:-$default_uid}" = "$default_uid" ] && [ "${PGID:-$default_gid}" = "$default_gid" ]
}

clean_archive() {
    FIRST_DOMAIN=$(echo "$CERTBOT_DOMAINS" | cut -d',' -f1 | tr -d ' ' | sed 's/^\*\.//')
    archive_dir="/etc/letsencrypt/archive/$FIRST_DOMAIN"
    if [ -d "$archive_dir" ]; then
        for prefix in cert chain fullchain privkey; do
            latest=$(ls "$archive_dir/${prefix}"*.pem 2>/dev/null | sort -t"$prefix" -k2 -n | tail -1)
            for f in "$archive_dir/${prefix}"*.pem; do
                [ -f "$f" ] || continue
                if [ "$f" != "$latest" ]; then
                    rm -f "$f"
                    debug_print "Cleaned old archive: $(basename "$f")"
                fi
            done
        done
    fi
}

run_certbot() {
    # Ensure the log directory is set to 700
    chmod 700 /var/log/letsencrypt
    chown "${PUID}:${PGID}" /var/log/letsencrypt

    if is_default_privileges; then
        certbot_cmd="certbot"
    else
        certbot_cmd="su-exec ${default_unprivileged_user} certbot"
    fi

    debug_flag=""
    [ "$DEBUG" = "true" ] && debug_flag="-v"

    debug_print "Running certbot with command: $certbot_cmd"

    set --
    if [ -n "$CERTBOT_CERT_NAME" ]; then
        set -- "$@" --cert-name "$CERTBOT_CERT_NAME"
    elif [ "$CERTBOT_EXPAND" = "true" ]; then
        set -- "$@" --expand
    fi

    $certbot_cmd $debug_flag certonly \
        --dns-cloudflare \
        --dns-cloudflare-credentials "$CLOUDFLARE_CREDENTIALS_FILE" \
        --dns-cloudflare-propagation-seconds "$CLOUDFLARE_PROPAGATION_SECONDS" \
        -d "$CERTBOT_DOMAINS" \
        --key-type "$CERTBOT_KEY_TYPE" \
        --email "$CERTBOT_EMAIL" \
        --server "$CERTBOT_SERVER" \
        --agree-tos \
        --non-interactive \
        --strict-permissions \
        --preferred-chain="ISRG Root X1" \
        "$@"
    exit_code=$?
    if [ $exit_code -ne 0 ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ❌ Certificate issuance failed (exit code: $exit_code)"
        exit 1
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✅ Certificate issued successfully"

    if [ "$REPLACE_SYMLINKS" = "true" ]; then
        replace_symlinks "/etc/letsencrypt/live"
    fi
    if [ "$CLEAN_ARCHIVE" = "true" ]; then
        clean_archive
    fi
}

run_renewal() {
    # Ensure the log directory is set to 700
    chmod 700 /var/log/letsencrypt
    chown "${PUID}:${PGID}" /var/log/letsencrypt

    if is_default_privileges; then
        certbot_cmd="certbot"
    else
        certbot_cmd="su-exec ${default_unprivileged_user} certbot"
    fi

    debug_flag=""
    [ "$DEBUG" = "true" ] && debug_flag="-v"

    $certbot_cmd $debug_flag renew \
        --dns-cloudflare \
        --dns-cloudflare-credentials "$CLOUDFLARE_CREDENTIALS_FILE" \
        --dns-cloudflare-propagation-seconds "$CLOUDFLARE_PROPAGATION_SECONDS" \
        --non-interactive
    exit_code=$?

    FIRST_DOMAIN=$(echo "$CERTBOT_DOMAINS" | cut -d',' -f1 | tr -d ' ' | sed 's/^\*\.//')

    if [ $exit_code -ne 0 ] || [ ! -f "/etc/letsencrypt/live/$FIRST_DOMAIN/fullchain.pem" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ⚠️ Renewal attempt failed. Re-issuing certificate..."
        rm -rf "/etc/letsencrypt/live/$FIRST_DOMAIN" "/etc/letsencrypt/renewal/$FIRST_DOMAIN.conf"
        $certbot_cmd $debug_flag certonly \
            --dns-cloudflare \
            --dns-cloudflare-credentials "$CLOUDFLARE_CREDENTIALS_FILE" \
            --dns-cloudflare-propagation-seconds "$CLOUDFLARE_PROPAGATION_SECONDS" \
            -d "$CERTBOT_DOMAINS" \
            --key-type "$CERTBOT_KEY_TYPE" \
            --email "$CERTBOT_EMAIL" \
            --server "$CERTBOT_SERVER" \
            --agree-tos \
            --non-interactive \
            --strict-permissions \
            --preferred-chain="ISRG Root X1"
        exit_code=$?
        if [ $exit_code -ne 0 ]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] ❌ Certificate re-issuance failed (exit code: $exit_code)"
            return $exit_code
        fi
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✅ Certificate re-issued successfully"
    fi

    if [ "$CLEAN_ARCHIVE" = "true" ]; then
        clean_archive
    fi
    if [ "$REPLACE_SYMLINKS" = "true" ]; then
        replace_symlinks "/etc/letsencrypt/live"
    fi
}

validate_environment_variables() {
    # Validate required environment variables
    for var in CERTBOT_DOMAINS CERTBOT_EMAIL CERTBOT_KEY_TYPE CERTBOT_SERVER CLOUDFLARE_CREDENTIALS_FILE CLOUDFLARE_PROPAGATION_SECONDS; do
        if [ -z "$(eval echo \$$var)" ]; then
            echo "Error: $var environment variable is not set"
            exit 1
        fi
    done
    # CLOUDFLARE_API_TOKEN is only required if the credentials file doesn't exist
    if [ ! -f "$CLOUDFLARE_CREDENTIALS_FILE" ] && [ -z "$CLOUDFLARE_API_TOKEN" ]; then
        echo "Error: CLOUDFLARE_API_TOKEN is not set and credentials file $CLOUDFLARE_CREDENTIALS_FILE does not exist"
        exit 1
    fi
}

################################################################################
# Main
################################################################################

trap cleanup TERM INT

# Ensure backwards compatibility with the old CERTBOT_DOMAIN environment variable
if [ -n "$CERTBOT_DOMAIN" ] && [ -z "$CERTBOT_DOMAINS" ]; then
    CERTBOT_DOMAINS=$CERTBOT_DOMAIN
fi

validate_environment_variables

if ! is_default_privileges; then
    configure_uid_and_gid
fi

fix_certbot_permissions

echo "=========================================="
echo "  🚀 Let's Get Encrypted!"
echo "  🌐 Domain: $CERTBOT_DOMAINS"
echo "  📧 Email: $CERTBOT_EMAIL"
echo "  🔑 Key Type: $CERTBOT_KEY_TYPE"
echo "  ⏰ Renewal Interval: ${RENEWAL_INTERVAL}s"
echo "  🕒 DNS Wait: ${CLOUDFLARE_PROPAGATION_SECONDS}s"
echo "=========================================="

# Create Cloudflare configuration file if it doesn't exist
if [ -f "$CLOUDFLARE_CREDENTIALS_FILE" ]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Using existing Cloudflare credentials: $CLOUDFLARE_CREDENTIALS_FILE"
else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Creating Cloudflare credentials file: $CLOUDFLARE_CREDENTIALS_FILE"
    echo "dns_cloudflare_api_token = $CLOUDFLARE_API_TOKEN" > "$CLOUDFLARE_CREDENTIALS_FILE"
    chmod 600 "$CLOUDFLARE_CREDENTIALS_FILE"
    if ! is_default_privileges; then
        chown "${PUID}:${PGID}" "$CLOUDFLARE_CREDENTIALS_FILE"
    fi
fi

# Check if a command was passed to the container
if [ $# -gt 0 ]; then
    if is_default_privileges; then
        exec "$@"
    else
        exec su-exec "${default_unprivileged_user}" "$@"
    fi
else
    FIRST_DOMAIN=$(echo "$CERTBOT_DOMAINS" | cut -d',' -f1 | tr -d ' ' | sed 's/^\*\.//')

    if [ "$FORCE_CERTONLY" = "true" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] 🔧 FORCE_CERTONLY enabled, re-issuing certificate..."
        rm -rf "/etc/letsencrypt/live/$FIRST_DOMAIN" "/etc/letsencrypt/renewal/$FIRST_DOMAIN.conf"
        run_certbot
    elif [ ! -d "/etc/letsencrypt/live/$FIRST_DOMAIN" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] No certificates found for $FIRST_DOMAIN, starting initial issuance..."
        run_certbot
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✅ Certificates exist for $FIRST_DOMAIN, running renewal..."
        run_renewal
    fi

    if [ "$RENEWAL_INTERVAL" = "0" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] RENEWAL_INTERVAL=0, exiting..."
        cleanup
    fi

    echo "-----------------------------------------------------------"
    # Infinite loop to keep the container running and periodically check for renewals
    while true; do
        current_timestamp=$(date +%s)
        next_timestamp=$((current_timestamp + RENEWAL_INTERVAL))
        next_run=$(date -r "$next_timestamp" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null || date '+%Y-%m-%d %H:%M:%S %z')
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Next renewal check at ${next_run}"

        sleep "$RENEWAL_INTERVAL" &
        sleep_pid=$!
        wait $sleep_pid
        wait_status=$?

        case $wait_status in
        0) : ;;
        *) cleanup ;;
        esac

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Checking certificate renewal..."
        if ! run_renewal; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] ⚠️ Renewal failed, will retry in ${RENEWAL_INTERVAL}s"
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✅ Renewal successful"
        fi
    done
fi
