#!/usr/bin/env bash
# Programa en el servidor el respaldo diario y la prueba semanal de restauracion.
# Si dejan de completarse, el ITSM crea un ticket (geimser_health_watch.rb).
set -euo pipefail
raiz="$(cd "$(dirname "$0")/.." && pwd)"

cat > /etc/cron.d/geimser <<CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
30 4 * * * root $raiz/scripts/backup_extra.sh 2>&1 | logger -t geimser-respaldo
0 6 * * 0 root $raiz/scripts/test_restore.sh 2>&1 | logger -t geimser-restauracion
CRON
chmod 644 /etc/cron.d/geimser
echo 'Tareas programadas en /etc/cron.d/geimser'
