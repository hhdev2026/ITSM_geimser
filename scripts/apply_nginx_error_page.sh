#!/usr/bin/env bash
# QA ITSM-09: reemplaza el "502 Bad Gateway" crudo de nginx por una pagina de
# recuperacion que reintenta sola y conserva la ruta del ticket (#ticket/zoom/N).
# Idempotente: se puede ejecutar varias veces sobre el nginx del host.
set -euo pipefail

cd "$(dirname "$0")/.."

ITSM_HOST="${ITSM_HOST:-itsm.geimser.cl}"
SITE_FILE="${SITE_FILE:-/etc/nginx/sites-available/itsm-geimser}"
ERROR_ROOT=/var/www/geimser-errors
SNIPPET=/etc/nginx/snippets/geimser-errors.conf

install -D -m 0644 branding/errors/geimser-50x.html "${ERROR_ROOT}/geimser-50x.html"

mkdir -p "$(dirname "$SNIPPET")"
cat >"$SNIPPET" <<'NGINX'
# Geimser ITSM: pagina amigable cuando Zammad no responde (502/503/504).
proxy_connect_timeout 5s;
proxy_intercept_errors on;
error_page 502 503 504 /geimser-50x.html;

location = /geimser-50x.html {
  root /var/www/geimser-errors;
  internal;
  add_header Cache-Control "no-store" always;
}
NGINX

if [ ! -f "$SITE_FILE" ]; then
  echo "No existe ${SITE_FILE}; ejecute primero scripts/setup_production_https.sh" >&2
  exit 1
fi

if ! grep -q 'include snippets/geimser-errors.conf;' "$SITE_FILE"; then
  cp "$SITE_FILE" "${SITE_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  # Inserta el include despues de cada server_name del ITSM (bloques 80 y 443).
  sed -i "/server_name[[:space:]]\+${ITSM_HOST//./\\.};/a\\  include snippets/geimser-errors.conf;" "$SITE_FILE"
fi

nginx -t
systemctl reload nginx
echo "Pagina de recuperacion 502 activa para ${ITSM_HOST}."
