#!/usr/bin/env bash
# QA ITSM-09: reune evidencia para correlacionar un 502 con el estado de los
# contenedores. Solo lectura. Uso: ./scripts/diagnose_502.sh [desde]
#   desde: ventana de logs para docker (por defecto 24h), p. ej. "2026-11-12T11:00:00"
set -uo pipefail

cd "$(dirname "$0")/.."

SINCE="${1:-24h}"
COMPOSE="docker-compose"
command -v docker-compose >/dev/null 2>&1 || COMPOSE="docker compose"

section() { printf '\n===== %s =====\n' "$1"; }

section "Host"
date -Is
uptime
free -m
df -h / | tail -1

section "Contenedores (estado, reinicios, OOM)"
for id in $($COMPOSE ps -q 2>/dev/null); do
  docker inspect -f '{{.Name}}  status={{.State.Status}}  health={{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}  restarts={{.RestartCount}}  oomkilled={{.State.OOMKilled}}  started={{.State.StartedAt}}  exit={{.State.ExitCode}}' "$id"
done

section "Uso de memoria/CPU"
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}'

section "OOM del kernel"
(journalctl -k --since "24 hours ago" 2>/dev/null || dmesg -T 2>/dev/null) | grep -iE 'out of memory|oom-kill|killed process' | tail -20 || true

section "nginx host: 502/503/504 recientes"
grep -hE '" (502|503|504) ' /var/log/nginx/access.log /var/log/nginx/access.log.1 2>/dev/null | tail -20 || true
section "nginx host: errores de upstream"
grep -hiE 'upstream|connect\(\) failed|timed out' /var/log/nginx/error.log /var/log/nginx/error.log.1 2>/dev/null | tail -20 || true

section "zammad-nginx: errores de upstream"
$COMPOSE logs --since "$SINCE" zammad-nginx 2>/dev/null | grep -iE 'upstream|502|connect\(\) failed' | tail -20 || true

section "zammad-railsserver: errores, reinicios de puma"
$COMPOSE logs --since "$SINCE" zammad-railsserver 2>/dev/null | grep -iE 'error|fatal|killed|worker|booted|listening|timeout' | tail -40 || true

section "Ticket que fallo en el QA (#ticket/zoom/164)"
$COMPOSE logs --since "$SINCE" zammad-railsserver 2>/dev/null | grep -E 'tickets/164|ticket_id=164' | tail -10 || true

echo
echo "Fin del diagnostico. Correlacione la hora del 502 con reinicios, OOM y errores de upstream."
