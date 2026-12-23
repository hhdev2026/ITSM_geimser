#!/usr/bin/env bash
# Cambia la clave de la base de datos por una al azar, sin mostrarla, y la deja
# en .env. Despues hay que recrear los servicios (lo hace scripts/deploy.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

nueva="$(openssl rand -hex 32)"
export POSTGRES_PASS="$nueva"
usuario="$(sed -n 's/^POSTGRES_USER=//p' .env | tail -1)"
usuario="${usuario:-zammad}"
base="$(sed -n 's/^POSTGRES_DB=//p' .env | tail -1)"
base="${base:-zammad_production}"

umask 077
copia="$(mktemp .env.previo.XXXXXX)"
cp -p .env "$copia"
{ grep -v '^POSTGRES_PASS=' "$copia" || true; printf 'POSTGRES_PASS=%s\n' "$nueva"; } > .env

# Por la entrada estandar, para que la clave no aparezca en la lista de procesos.
if ! printf "ALTER USER \"%s\" WITH PASSWORD '%s';\n" "$usuario" "$nueva" |
  docker compose exec -T zammad-postgresql psql -q -v ON_ERROR_STOP=1 -U "$usuario" -d "$base"; then
  cp -p "$copia" .env
  rm -f "$copia"
  echo 'No se cambio la clave; .env quedo como estaba.' >&2
  exit 1
fi
rm -f "$copia"
echo 'Clave de la base de datos cambiada. Falta recrear los servicios: scripts/deploy.sh'
