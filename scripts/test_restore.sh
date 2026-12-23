#!/usr/bin/env bash
# Restaura el ultimo respaldo en una base aparte, comprueba que tenga datos y la
# borra. No toca la base en uso.
set -euo pipefail
cd "$(dirname "$0")/.."

prueba=geimser_prueba_restauracion
usuario="$(sed -n 's/^POSTGRES_USER=//p' .env | tail -1)"
usuario="${usuario:-zammad}"
proyecto="$(docker compose config --format json | sed -n 's/^  "name": "\(.*\)",$/\1/p')"
respaldos="$(docker volume inspect -f '{{.Mountpoint}}' "${proyecto}_zammad-backup")"
sql() { docker compose exec -T zammad-postgresql psql -qAt -v ON_ERROR_STOP=1 -U "$usuario" "$@"; }

ultimo="$(find "$respaldos" -name '*_zammad_db.psql.gz' -type f | sort | tail -1)"
[ -n "$ultimo" ] || { echo 'No hay respaldos.' >&2; exit 1; }

sql -d postgres -c "DROP DATABASE IF EXISTS $prueba" -c "CREATE DATABASE $prueba"
trap 'sql -d postgres -c "DROP DATABASE IF EXISTS $prueba"' EXIT
gunzip -c "$ultimo" | sql -d "$prueba" > /dev/null

usuarios="$(sql -d "$prueba" -c 'SELECT count(*) FROM users')"
tickets="$(sql -d "$prueba" -c 'SELECT count(*) FROM tickets')"
[ "$usuarios" -gt 1 ] && [ "$tickets" -gt 0 ] || { echo "Respaldo sin datos: $usuarios usuarios, $tickets tickets." >&2; exit 1; }
date -Is > "$respaldos/geimser-restauracion.ok"
echo "Restauracion correcta de $(basename "$ultimo"): $usuarios usuarios, $tickets tickets."
