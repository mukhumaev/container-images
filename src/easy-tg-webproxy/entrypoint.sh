#!/usr/bin/env bash
set -euo pipefail

# Функции логирования / Logging functions
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1"
}

log_err() {
    printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >&2
}

# Очистка временных файлов и остановка процессов
cleanup() {
    local exit_code=$?
    log "Stopping processes and cleaning up temporary files..."
    rm -f /tmp/config.json /tmp/profiles.json /tmp/ProxySecret /tmp/ProxyConfig /tmp/token.key
    kill -TERM "${MTPROXY_PID:-}" "${TGPROXY_PID:-}" 2>/dev/null || true
    wait 2>/dev/null || true
    log "Shutdown complete (exit code: ${exit_code})."
}
trap cleanup EXIT INT TERM

# На случай аварийного завершения предыдущего запуска чистим /tmp заранее
rm -f /tmp/config.json /tmp/profiles.json /tmp/ProxySecret /tmp/ProxyConfig /tmp/token.key

log "Initializing environment variables..."

TGPROXY_BASEPATH="${TGPROXY_BASEPATH:-/}"
TGPROXY_DOMAIN="${TGPROXY_DOMAIN:?Set domain in environ TGPROXY_DOMAIN / Укажите домен в переменной TGPROXY_DOMAIN}"
TGPROXY_LISTEN="${TGPROXY_LISTEN:-127.0.0.1:8080}"
TGPROXY_ADMIN_LISTEN="${TGPROXY_ADMIN_LISTEN:-127.0.0.1:8081}"
SITE_DIR="${SITE_DIR:-/srv/tproxy-site}"
TOKEN_KEY_FILE="${TOKEN_KEY_FILE:-/etc/tproxy/token.key}"

BACKEND_PORT="${BACKEND_PORT:-2398}"
MTPROXY_STATS_PORT="${MTPROXY_STATS_PORT:-8888}"
MTPROXY_WORKERS="${MTPROXY_WORKERS:-1}"
MTPROXY_MAX_CONN="${MTPROXY_MAX_CONN:-4096}"

SECRET="${SECRET:-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')}"

# Валидация секрета (ровно 32 hex-символа)
if [[ ! "${SECRET}" =~ ^[0-9a-fA-F]{32}$ ]]; then
    log_err "SECRET must be exactly 32 hex characters (got: '${SECRET}')"
    exit 1
fi

# Удаляем начальные и конечные слеши из пути (пустая строка "" для корня)
CLEAN_PATH="${TGPROXY_BASEPATH#/}"
CLEAN_PATH="${CLEAN_PATH%/}"

tcurl() {
    curl --fail --silent --show-error --location \
         --connect-timeout 10 --max-time 30 \
         --proto '=https' --proto-redir '=https' --tlsv1.2 "$@"
}

log "Checking masking target (upstream / static site)..."

if [ -n "${TGPROXY_PUBLIC_UPSTREAM:-}" ]; then
    USE_UPSTREAM=true
    log "Using external upstream: ${TGPROXY_PUBLIC_UPSTREAM}"
elif [ -f "${SITE_DIR}/index.html" ]; then
    USE_UPSTREAM=false
    log "Using local static site from directory: ${SITE_DIR}"
else
    log_err "TGPROXY_PUBLIC_UPSTREAM is not set and ${SITE_DIR}/index.html was not found"
    exit 1
fi

log "Checking and provisioning session encryption key (token.key)..."

if [ ! -f "${TOKEN_KEY_FILE}" ]; then
    log "Provisioning persistent 32-byte token key (${TOKEN_KEY_FILE})..."
    mkdir -p "$(dirname "${TOKEN_KEY_FILE}")"
    head -c 32 /dev/urandom > "${TOKEN_KEY_FILE}"
    chmod 0400 "${TOKEN_KEY_FILE}"
fi

# install безопасно перезапишет файл даже если у старого права 0400
install -m 0400 "${TOKEN_KEY_FILE}" /tmp/token.key

log "Generating configuration files /tmp/config.json and /tmp/profiles.json..."

if command -v jq >/dev/null 2>&1; then
    if [ "${USE_UPSTREAM}" = true ]; then
        jq -n \
            --arg admin "${TGPROXY_ADMIN_LISTEN}" \
            --arg path "${CLEAN_PATH}" \
            --arg host "${TGPROXY_DOMAIN}" \
            --arg upstream "${TGPROXY_PUBLIC_UPSTREAM}" \
            '{
                admin_listen: $admin,
                base_path: $path,
                public_hostname: $host,
                profiles_file: "/tmp/profiles.json",
                public_upstream: $upstream
            }' > /tmp/config.json
    else
        jq -n \
            --arg listen "${TGPROXY_LISTEN}" \
            --arg admin "${TGPROXY_ADMIN_LISTEN}" \
            --arg path "${CLEAN_PATH}" \
            --arg host "${TGPROXY_DOMAIN}" \
            --arg dir "${SITE_DIR}" \
            '{
                listen: $listen,
                admin_listen: $admin,
                base_path: $path,
                public_hostname: $host,
                profiles_file: "/tmp/profiles.json",
                public_dir: $dir,
                static_routes: "exact"
            }' > /tmp/config.json
    fi

    jq -n \
        --arg secret "${SECRET}" \
        --arg backend "127.0.0.1:${BACKEND_PORT}" \
        '{
            profiles: [{
                name: "default",
                secret: $secret,
                backend: $backend,
                carrier_mode: "https"
            }]
        }' > /tmp/profiles.json
else
    if [ "${USE_UPSTREAM}" = true ]; then
        PUBLIC_TARGET="\"public_upstream\": \"${TGPROXY_PUBLIC_UPSTREAM}\""
    else
        PUBLIC_TARGET="\"public_dir\": \"${SITE_DIR}\", \"static_routes\": \"exact\""
    fi

    cat <<CFGEOF > /tmp/config.json
{
  "listen": "${TGPROXY_LISTEN}",
  "admin_listen": "${TGPROXY_ADMIN_LISTEN}",
  "base_path": "${CLEAN_PATH}",
  "public_hostname": "${TGPROXY_DOMAIN}",
  "profiles_file": "/tmp/profiles.json",
  ${PUBLIC_TARGET}
}
CFGEOF

    cat <<PROFEOF > /tmp/profiles.json
{
  "profiles": [
    {
      "name": "default",
      "secret": "${SECRET}",
      "backend": "127.0.0.1:${BACKEND_PORT}",
      "carrier_mode": "https"
    }
  ]
}
PROFEOF
fi

chmod 0400 /tmp/config.json /tmp/profiles.json

log "Downloading current Telegram proxy secret and server configuration..."

tcurl --output /tmp/ProxySecret "https://core.telegram.org/getProxySecret"
if [ "$(wc -c < /tmp/ProxySecret)" -ne 128 ]; then
    log_err "Downloaded ProxySecret has invalid size (expected 128 bytes)"
    exit 1
fi

tcurl --output /tmp/ProxyConfig "https://core.telegram.org/getProxyConfig"
if [ "$(wc -c < /tmp/ProxyConfig)" -lt 100 ] || \
   ! grep -q '^default ' /tmp/ProxyConfig || \
   ! grep -q '^proxy_for ' /tmp/ProxyConfig; then
    log_err "Downloaded ProxyConfig failed validation"
    exit 1
fi

log "Telegram configuration downloaded and verified successfully."

# Формируем ссылку для WEB-прокси / Generate link for WEB-proxy
if [ -z "${CLEAN_PATH}" ]; then
    PUBLIC_SERVER="${TGPROXY_DOMAIN}"
    ENCODED_SERVER="${TGPROXY_DOMAIN}"
else
    PUBLIC_SERVER="${TGPROXY_DOMAIN}/${CLEAN_PATH}"
    ENCODED_SERVER="${TGPROXY_DOMAIN}%2F${CLEAN_PATH//\//%2F}"
fi

# Выполняем всегда, даже если CLEAN_PATH пустой:
LINK_SECRET=$(
    printf '70%s\n' "${SECRET}" \
        | sed 's/../\\x&/g' \
        | { IFS= read -r hex_str && printf '%b' "$hex_str"; } \
        | base64 \
        | tr -d '\n=' \
        | tr '+/' '-_'
)

TG_LINK="tg://webproxy?server=${ENCODED_SERVER}&secret=${LINK_SECRET}"
HTTPS_LINK="https://t.me/${ENCODED_SERVER}&secret=${LINK_SECRET}"

echo "=================================================="
echo "Proxy server (manual): ${PUBLIC_SERVER}"
echo "Proxy secret (manual): ${LINK_SECRET}"
echo "TG link (app / QR):    ${TG_LINK}"
echo "HTTPS link (browser):  ${HTTPS_LINK}"
echo "=================================================="

if command -v qrencode >/dev/null 2>&1; then
    log "Generating QR code for quick connection..."
    qrencode -t ANSIUTF8 -m 2 "${TG_LINK}"
fi

log "Starting MTProto proxy (port ${BACKEND_PORT}, workers ${MTPROXY_WORKERS})..."

LOCAL_IP=$(hostname -i | awk '{print $1}')
# Если у контейнера белый IP или проброшены порты, укажите внешний IP сервера:
PUBLIC_IP=$(tcurl -4 https://ifconfig.me || echo "${LOCAL_IP}")
/MTProxy/objs/bin/mtproto-proxy \
    -u nobody \
    -p "${MTPROXY_STATS_PORT}" \
    -H "${BACKEND_PORT}" \
    -S "${SECRET}" \
    --nat-info "${LOCAL_IP}:${PUBLIC_IP}" \
    --aes-pwd /tmp/ProxySecret \
    /tmp/ProxyConfig \
    -M "${MTPROXY_WORKERS}" \
    -C "${MTPROXY_MAX_CONN}" &
MTPROXY_PID=$!

log "Starting tproxy-server on ${TGPROXY_LISTEN}..."
tproxy-server -config /tmp/config.json &
TGPROXY_PID=$!

log "All services are up and running (PIDs: MTProxy=${MTPROXY_PID}, tproxy=${TGPROXY_PID})."

wait -n "$MTPROXY_PID" "$TGPROXY_PID"

