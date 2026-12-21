
#!/usr/bin/with-contenv bashio

echo "Starting Squid Proxy Add-on..."

source /usr/lib/bashio/bashio.sh

# Core Configuration
DEBUG_MODE=$(bashio::config 'debug')
ENABLE_HTTP=$(bashio::config 'enable_http')
ENABLE_HTTPS=$(bashio::config 'enable_https')
USE_LETSENCRYPT=$(bashio::config 'use_letsencrypt')
LE_EMAIL=$(bashio::config 'letsencrypt_email')
PROXY_DOMAIN=$(bashio::config 'proxy_domain')
HTTPS_LISTENER=""

SQUID_CERT="/tmp/squid.crt"
SQUID_KEY="/tmp/squid.key"

# Persistence directories
mkdir -p /data/letsencrypt/work /data/letsencrypt/logs /data/self-signed
chown -R root:root /data/letsencrypt
chmod -R 755 /data/letsencrypt
chown -R squid:squid /data/self-signed

# HTTPS certificate setup
if [ "$ENABLE_HTTPS" = "true" ]; then
    if [ "$PROXY_DOMAIN" = "homeassistant.local" ] || [ -z "$PROXY_DOMAIN" ]; then
        bashio::log.warning "Invalid HTTPS domain. Falling back to HTTP."
        ENABLE_HTTPS="false"
    else
        if [ "$USE_LETSENCRYPT" = "true" ]; then
            bashio::log.info "Mode: Let's Encrypt"

            if [ -z "$LE_EMAIL" ]; then
                bashio::log.error "Missing email. Using self-signed certificate."
                USE_LETSENCRYPT="false"
            else
                CB_LOG_OPTS="--quiet"
                if [ "$DEBUG_MODE" = "true" ]; then
                    CB_LOG_OPTS="--verbose"
                fi

                CB_OPTS="--config-dir /data/letsencrypt --work-dir /data/letsencrypt/work --logs-dir /data/letsencrypt/logs --no-random-sleep-on-renew --non-interactive"

                certbot certificates ${CB_OPTS} > /tmp/certs.txt 2>/dev/null || true

                FOUND_PATH=$(grep -A 12 "Certificate Name: ${PROXY_DOMAIN}" /tmp/certs.txt 2>/dev/null | grep "Certificate Path:" | sed 's/.*Certificate Path: //' | xargs || true)

                if [ -n "$FOUND_PATH" ] && [ -r "$FOUND_PATH" ]; then
                    LE_CERT_FILE="$FOUND_PATH"
                    LE_KEY_FILE=$(dirname "$FOUND_PATH")/privkey.pem
                else
                    certbot certonly --standalone \
                        ${CB_OPTS} ${CB_LOG_OPTS} \
                        --agree-tos --email "${LE_EMAIL}" \
                        -d "${PROXY_DOMAIN}" \
                        --preferred-challenges http \
                        --keep-until-expiring || bashio::log.error "Certbot failed."

                    certbot certificates ${CB_OPTS} > /tmp/certs.txt 2>/dev/null || true

                    LE_CERT_FILE=$(grep -A 12 "Certificate Name: ${PROXY_DOMAIN}" /tmp/certs.txt 2>/dev/null | grep "Certificate Path:" | sed 's/.*Certificate Path: //' | xargs || true)

                    if [ -n "$LE_CERT_FILE" ]; then
                        LE_KEY_FILE=$(dirname "$LE_CERT_FILE")/privkey.pem
                    fi
                fi

                if [ -n "$LE_CERT_FILE" ] && [ -r "$LE_CERT_FILE" ]; then
                    chgrp -R squid /data/letsencrypt
                    chmod -R g+rX /data/letsencrypt

                    ln -sf "${LE_CERT_FILE}" "${SQUID_CERT}"
                    ln -sf "${LE_KEY_FILE}" "${SQUID_KEY}"
                else
                    bashio::log.error "Let's Encrypt failed. Using self-signed."
                    USE_LETSENCRYPT="false"
                fi
            fi
        fi

        # Self-signed certificate
        if [ "$USE_LETSENCRYPT" != "true" ]; then
            SELF_CERT_DIR="/data/self-signed"
            mkdir -p "${SELF_CERT_DIR}"

            PERS_CRT="${SELF_CERT_DIR}/squid.crt"
            PERS_KEY="${SELF_CERT_DIR}/squid.key"

            if [ -r "${PERS_CRT}" ]; then
                CURRENT_CN=$(openssl x509 -noout -subject -in "${PERS_CRT}" | sed -n 's/.*CN[ =]*//p' | sed 's/[, ].*//')

                if [ "$CURRENT_CN" != "$PROXY_DOMAIN" ]; then
                    rm -f "${PERS_CRT}" "${PERS_KEY}"
                fi
            fi

            if [ ! -r "${PERS_CRT}" ]; then
                openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 \
                    -keyout "${PERS_KEY}" -out "${PERS_CRT}" \
                    -subj "/C=DE/ST=Berlin/L=Berlin/O=HomeAssistant/OU=Squid/CN=${PROXY_DOMAIN}"
            fi

            ln -sf "${PERS_CRT}" "${SQUID_CERT}"
            ln -sf "${PERS_KEY}" "${SQUID_KEY}"
        fi

        HTTPS_LISTENER="https_port 3129 cert=${SQUID_CERT} key=${SQUID_KEY}"
    fi
fi

# Authentication DISABLED
echo "Proxy authentication: DISABLED"

# Network configuration
ALLOW_ALL=$(bashio::config 'allow_all')
NETWORK_ACL_LINES=""
ACCESS_RULES=""

if [ "$ALLOW_ALL" = "true" ]; then
    echo "WARNING: Proxy accessible from all IP addresses"
    ACCESS_RULES="http_access allow all"
else
    echo "Configuring restricted local network access"

    for network in $(bashio::config 'allowed_networks'); do
        echo "Adding allowed network: $network"
        NETWORK_ACL_LINES="${NETWORK_ACL_LINES}acl allowed_net src $network\n"
    done

    ACCESS_RULES="http_access allow allowed_net"
fi

# HTTP port
ENABLE_HTTP=$(bashio::config 'enable_http' 'true')
HTTP_LISTENER=""

if [ "$ENABLE_HTTP" = "true" ]; then
    HTTP_LISTENER="http_port 3128"
fi

if [ "$ENABLE_HTTP" != "true" ] && [ "$ENABLE_HTTPS" != "true" ]; then
    bashio::log.error "No proxy port enabled. Enabling HTTP 3128."
    HTTP_LISTENER="http_port 3128"
fi

# Logging
DEBUG_MODE=$(bashio::config 'debug')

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

# Squid configuration
echo "Generating Squid configuration..."
NEW_SQUID_CONF="/tmp/squid.conf"

SAFE_PORTS_LINES="acl Safe_ports port 443"

if [ "$ENABLE_HTTP" = "true" ] || [ "$USE_LETSENCRYPT" = "true" ]; then
    SAFE_PORTS_LINES="${SAFE_PORTS_LINES}\nacl Safe_ports port 80"
fi

# Cache configuration
CACHE_CONFIG_LINES=""

if [ "$(bashio::config 'cache_enabled')" = "true" ]; then
    CACHE_MEM=$(bashio::config 'cache_mem_size_mb')
    CACHE_DISK=$(bashio::config 'cache_disk_size_mb')
    CACHE_OBJ_MAX=$(bashio::config 'cache_max_object_size_mb')

    mkdir -p /tmp/squid_cache
    chown -R squid:squid /tmp/squid_cache

    CACHE_CONFIG_LINES="# Caching enabled
cache_mem ${CACHE_MEM} MB
maximum_object_size_in_memory 512 KB
maximum_object_size ${CACHE_OBJ_MAX} MB
cache_dir ufs /tmp/squid_cache ${CACHE_DISK} 16 256
minimum_object_size 0 KB
cache_swap_low 90
cache_swap_high 95"
else
    CACHE_CONFIG_LINES="# Caching disabled
cache deny all"
fi

# Generate configuration WITHOUT authentication
printf "# Squid Proxy Config
# Port security
${SAFE_PORTS_LINES}

acl SSL_ports port 443
acl CONNECT method CONNECT

# Access control
http_access allow manager localhost
http_access deny manager

http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports

${NETWORK_ACL_LINES}

${ACCESS_RULES}

http_access deny all

# Listeners
${HTTP_LISTENER}
${HTTPS_LISTENER}

# Performance
${CACHE_CONFIG_LINES}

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
" > "${NEW_SQUID_CONF}"

# Apply configuration
if [ -f /tmp/squid.conf ] && diff "${NEW_SQUID_CONF}" /tmp/squid.conf > /dev/null; then
    echo "Configuration unchanged."
else
    echo "Applying new configuration..."
    mv "${NEW_SQUID_CONF}" /tmp/squid.conf
fi

# Initialize cache if enabled
if [ "$(bashio::config 'cache_enabled')" = "true" ]; then
    if [ ! -d "/tmp/squid_cache/00" ]; then
        squid -z -N -f /tmp/squid.conf 2>/dev/null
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
            if certbot renew ${CB_OPTS} ${CB_LOG_OPTS} \
                --preferred-challenges http \
                --deploy-hook "squid -k reconfigure -f /tmp/squid.conf"; then
                bashio::log.info "Certificate renewal check completed."
            else
                bashio::log.error "Certificate renewal check failed."
            fi

            sleep 43200
        done
    ) &
fi

# Startup information
echo "----------------------------------------------------"
echo "Standard Proxy: ${HTTP_LISTENER}"
echo "Authentication: DISABLED"
echo "Allowed networks: $(bashio::config 'allowed_networks')"
echo "Logging: $([ "$DEBUG_MODE" = "true" ] && echo "VERBOSE" || echo "MINIMAL")"
echo "Squid is starting."

# Monitoring dashboard
gunicorn -w 1 --chdir /monitoring -b "[::]:8099" monitor:app &

# Start Squid
exec squid -N -f /tmp/squid.conf
