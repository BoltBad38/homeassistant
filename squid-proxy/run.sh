#!/usr/bin/env bash

# Load Home Assistant Bashio
if [ -f /usr/lib/bashio/bashio.sh ]; then
    source /usr/lib/bashio/bashio.sh
elif [ -f /usr/lib/bashio ]; then
    source /usr/lib/bashio
else
    echo "ERROR: Bashio not found!"
    exit 1
fi

echo "Starting Squid Proxy Add-on..."

# Core Configuration
DEBUG_MODE=$(bashio::config 'debug')
ENABLE_HTTP=$(bashio::config 'enable_http')
ENABLE_HTTPS=$(bashio::config 'enable_https')
USE_LETSENCRYPT=$(bashio::config 'use_letsencrypt')
LE_EMAIL=$(bashio::config 'letsencrypt_email')
PROXY_DOMAIN=$(bashio::config 'proxy_domain')
HTTPS_LISTENER=""
HTTP_LISTENER=""

SQUID_CERT="/tmp/squid.crt"
SQUID_KEY="/tmp/squid.key"

# Directories
mkdir -p /data/letsencrypt/work /data/letsencrypt/logs /data/self-signed
chown -R root:root /data/letsencrypt
chmod -R 755 /data/letsencrypt
chown -R squid:squid /data/self-signed

# HTTPS setup
if [ "$ENABLE_HTTPS" = "true" ]; then
    if [ "$PROXY_DOMAIN" = "homeassistant.local" ] || [ -z "$PROXY_DOMAIN" ]; then
        echo "Invalid HTTPS domain. Disabling HTTPS."
        ENABLE_HTTPS="false"
    else
        if [ "$USE_LETSENCRYPT" = "true" ]; then
            CB_LOG_OPTS="--quiet"
            [ "$DEBUG_MODE" = "true" ] && CB_LOG_OPTS="--verbose"

            CB_OPTS="--config-dir /data/letsencrypt --work-dir /data/letsencrypt/work --logs-dir /data/letsencrypt/logs --no-random-sleep-on-renew --non-interactive"

            if [ -z "$LE_EMAIL" ]; then
                echo "Missing Let's Encrypt email. Using self-signed certificate."
                USE_LETSENCRYPT="false"
            else
                certbot certificates ${CB_OPTS} > /tmp/certs.txt 2>/dev/null || true

                LE_CERT_FILE=$(grep -A 12 "Certificate Name: ${PROXY_DOMAIN}" /tmp/certs.txt 2>/dev/null | grep "Certificate Path:" | sed 's/.*Certificate Path: //' | xargs || true)

                if [ -z "$LE_CERT_FILE" ] || [ ! -r "$LE_CERT_FILE" ]; then
                    certbot certonly --standalone \
                        ${CB_OPTS} ${CB_LOG_OPTS} \
                        --agree-tos --email "${LE_EMAIL}" \
                        -d "${PROXY_DOMAIN}" \
                        --preferred-challenges http \
                        --keep-until-expiring || true

                    certbot certificates ${CB_OPTS} > /tmp/certs.txt 2>/dev/null || true

                    LE_CERT_FILE=$(grep -A 12 "Certificate Name: ${PROXY_DOMAIN}" /tmp/certs.txt 2>/dev/null | grep "Certificate Path:" | sed 's/.*Certificate Path: //' | xargs || true)
                fi

                if [ -n "$LE_CERT_FILE" ] && [ -r "$LE_CERT_FILE" ]; then
                    LE_KEY_FILE="$(dirname "$LE_CERT_FILE")/privkey.pem"
                    chgrp -R squid /data/letsencrypt
                    chmod -R g+rX /data/letsencrypt
                    ln -sf "$LE_CERT_FILE" "$SQUID_CERT"
                    ln -sf "$LE_KEY_FILE" "$SQUID_KEY"
                else
                    echo "Let's Encrypt failed. Using self-signed."
                    USE_LETSENCRYPT="false"
                fi
            fi
        fi

        # Self-signed certificate
        if [ "$USE_LETSENCRYPT" != "true" ]; then
            SELF_CERT_DIR="/data/self-signed"
            PERS_CRT="${SELF_CERT_DIR}/squid.crt"
            PERS_KEY="${SELF_CERT_DIR}/squid.key"

            if [ -r "$PERS_CRT" ]; then
                CURRENT_CN=$(openssl x509 -noout -subject -in "$PERS_CRT" | sed -n 's/.*CN[ =]*//p' | sed 's/[, ].*//')
                if [ "$CURRENT_CN" != "$PROXY_DOMAIN" ]; then
                    rm -f "$PERS_CRT" "$PERS_KEY"
                fi
            fi

            if [ ! -r "$PERS_CRT" ]; then
                openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 \
                    -keyout "$PERS_KEY" -out "$PERS_CRT" \
                    -subj "/C=DE/ST=Berlin/L=Berlin/O=HomeAssistant/OU=Squid/CN=${PROXY_DOMAIN}"
            fi

            ln -sf "$PERS_CRT" "$SQUID_CERT"
            ln -sf "$PERS_KEY" "$SQUID_KEY"
        fi

        HTTPS_LISTENER="https_port 3129 cert=${SQUID_CERT} key=${SQUID_KEY}"
    fi
fi

# Authentication disabled
echo "Authentication: DISABLED"

# Network ACL
NETWORK_ACL_LINES="acl allowed_net src 192.168.178.0/24"
ACCESS_RULES="http_access allow allowed_net"

echo "Allowed network: 192.168.178.0/24"

# HTTP listener
if [ "$ENABLE_HTTP" = "true" ]; then
    HTTP_LISTENER="http_port 3128"
fi

if [ "$ENABLE_HTTP" != "true" ] && [ "$ENABLE_HTTPS" != "true" ]; then
    echo "No listener enabled. Enabling HTTP."
    ENABLE_HTTP="true"
    HTTP_LISTENER="http_port 3128"
fi

# Logging
mkdir -p /var/log/squid
touch /var/log/squid/access.log /var/log/squid/cache.log
chown -R squid:squid /var/log/squid

if [ "$DEBUG_MODE" = "true" ]; then
    ACCESS_LOG="access_log /var/log/squid/access.log combined"
    DEBUG_OPTIONS="debug_options ALL,1"
    tail -f /var/log/squid/access.log /var/log/squid/cache.log &
else
    ACCESS_LOG="access_log none"
    DEBUG_OPTIONS=""
fi

CACHE_LOG="cache_log /var/log/squid/cache.log"

# Safe ports
SAFE_PORTS_LINES="acl Safe_ports port 443"
if [ "$ENABLE_HTTP" = "true" ] || [ "$USE_LETSENCRYPT" = "true" ]; then
    SAFE_PORTS_LINES="${SAFE_PORTS_LINES}
acl Safe_ports port 80"
fi

# Cache
if [ "$(bashio::config 'cache_enabled')" = "true" ]; then
    CACHE_MEM=$(bashio::config 'cache_mem_size_mb')
    CACHE_DISK=$(bashio::config 'cache_disk_size_mb')
    CACHE_OBJ_MAX=$(bashio::config 'cache_max_object_size_mb')

    mkdir -p /tmp/squid_cache
    chown -R squid:squid /tmp/squid_cache

    CACHE_CONFIG_LINES="
cache_mem ${CACHE_MEM} MB
maximum_object_size_in_memory 512 KB
maximum_object_size ${CACHE_OBJ_MAX} MB
cache_dir ufs /tmp/squid_cache ${CACHE_DISK} 16 256
minimum_object_size 0 KB
cache_swap_low 90
cache_swap_high 95"
else
    CACHE_CONFIG_LINES="
cache deny all"
fi

# Generate Squid configuration
NEW_SQUID_CONF="/tmp/squid.conf"

cat > "$NEW_SQUID_CONF" <<EOF
# Squid Proxy Config

${SAFE_PORTS_LINES}

acl SSL_ports port 443
acl CONNECT method CONNECT

# Network access
${NETWORK_ACL_LINES}

# Local management
http_access allow manager localhost
http_access deny manager

# Port security
http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports

# Allow local network without authentication
${ACCESS_RULES}

# Deny everything else
http_access deny all

# Listeners
${HTTP_LISTENER}
${HTTPS_LISTENER}

# Cache
${CACHE_CONFIG_LINES}

# Privacy
via off
forwarded_for delete
request_header_access X-Forwarded-For deny all
request_header_access Via deny all
request_header_access Proxy-Connection deny all
request_header_access Proxy-Authorization deny all
request_header_access Cache-Control deny all

# Logging
${ACCESS_LOG}
${CACHE_LOG}
${DEBUG_OPTIONS}

# Process management
pid_filename /var/run/squid.pid
cache_effective_user squid
cache_effective_group squid
EOF

# Validate configuration before starting
echo "Checking Squid configuration..."

if ! squid -k parse -f "$NEW_SQUID_CONF"; then
    echo "FATAL: Invalid Squid configuration."
    exit 1
fi

echo "Squid configuration is valid."

# Cache initialization
if [ "$(bashio::config 'cache_enabled')" = "true" ]; then
    if [ ! -d "/tmp/squid_cache/00" ]; then
        squid -z -N -f "$NEW_SQUID_CONF" || exit 1
    fi
    chown -R squid:squid /tmp/squid_cache
fi

# Permissions
mkdir -p /var/cache/squid
chown -R squid:squid /var/cache/squid /var/log/squid

# Let's Encrypt renewal
if [ "$USE_LETSENCRYPT" = "true" ]; then
    (
        while true; do
            certbot renew ${CB_OPTS} ${CB_LOG_OPTS} \
                --preferred-challenges http \
                --deploy-hook "squid -k reconfigure -f /tmp/squid.conf" || true
            sleep 43200
        done
    ) &
fi

# Startup
echo "----------------------------------------"
echo "Proxy: ${HTTP_LISTENER}"
echo "HTTPS: ${HTTPS_LISTENER}"
echo "Authentication: DISABLED"
echo "Network: 192.168.178.0/24"
echo "----------------------------------------"

# Monitoring
gunicorn -w 1 --chdir /monitoring -b "[::]:8099" monitor:app &

# Start Squid
exec squid -N -f "$NEW_SQUID_CONF"
