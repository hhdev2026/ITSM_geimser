#!/usr/bin/env bash
# Respalda lo que el respaldo de Zammad no incluye: MeshCentral (con las llaves
# de los agentes), .env, nginx y certificados. Contiene secretos: solo root.
# La copia fuera del servidor son las instantaneas automaticas de Lightsail.
set -euo pipefail
cd "$(dirname "$0")/.."

destino="${GEIMSER_BACKUP_DIR:-/var/backups/geimser}"
dias="${GEIMSER_BACKUP_DAYS:-7}"
proyecto="$(docker compose config --format json | sed -n 's/^  "name": "\(.*\)",$/\1/p')"
volumen() { docker volume inspect -f '{{.Mountpoint}}' "${proyecto}_$1"; }

umask 077
mkdir -p "$destino"
archivo="$destino/$(date +%Y%m%d%H%M%S)_geimser_extra.tar.gz"
rutas=("$(volumen meshcentral-data)" "$PWD/.env")
for ruta in /etc/nginx/sites-available /etc/letsencrypt; do
  if [ -e "$ruta" ]; then rutas+=("$ruta"); fi
done

# tar devuelve 1 si MeshCentral escribio mientras se copiaba: su base solo
# agrega lineas, asi que la copia sirve. Cualquier otro codigo es un fallo.
codigo=0
tar -czf "$archivo.parcial" --warning=no-file-changed -P "${rutas[@]}" || codigo=$?
if [ "$codigo" -gt 1 ]; then
  rm -f "$archivo.parcial"
  exit "$codigo"
fi
# A un archivo: "grep -q" cortaria a tar y pipefail lo contaria como error.
lista="$(tar -tzPf "$archivo.parcial")"
grep -q 'meshcentral-data/_data/config.json$' <<< "$lista"
mv "$archivo.parcial" "$archivo"

find "$destino" -name '*_geimser_extra.tar.gz' -type f -mtime "+$dias" -delete
date -Is > "$(volumen zammad-backup)/geimser-extra.ok"
echo "Respaldo listo: $archivo"
