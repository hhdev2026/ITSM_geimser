#!/usr/bin/env bash
# Despliega la ultima version de main y, si no queda funcionando, vuelve a la
# anterior. En el servidor: sudo scripts/deploy.sh
set -euo pipefail
cd "$(dirname "$0")/.."

# main() evita que bash lea a medias este archivo cuando git lo actualiza.
main() {
  exec 9> /tmp/geimser-deploy.lock
  flock -n 9 || { echo 'Ya hay un despliegue en curso.' >&2; exit 1; }

  local servicios=(zammad-backup zammad-init zammad-nginx zammad-railsserver zammad-scheduler zammad-websocket)
  local version imagen anterior estaba
  version="$(sed -n 's/^VERSION=//p' .env | tail -1)"
  imagen="itsm-geimser-zammad:${version:-7.0.1-0048}"
  anterior="${GEIMSER_PREVIOUS_COMMIT:-$(git rev-parse HEAD)}"

  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo 'Hay cambios sin guardar en el servidor; no se despliega.' >&2
    exit 1
  fi
  [ "${GEIMSER_SKIP_PULL:-}" = 1 ] || git pull -q --ff-only
  echo "De $(git rev-parse --short "$anterior") a $(git rev-parse --short HEAD)"

  docker compose config -q
  estaba="$(docker image inspect -f '{{.Id}}' "$imagen" 2>/dev/null || true)"
  if [ -n "$estaba" ]; then docker tag "$imagen" itsm-geimser-zammad:anterior; fi

  if docker compose build "${servicios[@]}" && docker compose up -d && funciona; then
    docker image prune -f > /dev/null
    echo 'DEPLOY-OK'
    return
  fi

  echo 'La version nueva no quedo funcionando; vuelvo a la anterior.' >&2
  docker compose ps -a >&2 || true
  git reset -q --hard "$anterior"
  if [ -n "$estaba" ]; then docker tag itsm-geimser-zammad:anterior "$imagen"; fi
  docker compose up -d
  if funciona; then echo 'DEPLOY-REVERTIDO'; else echo 'DEPLOY-FALLO: revisar a mano.'; fi
  exit 1
}

# Responde la aplicacion completa a traves de nginx, no solo el contenedor.
funciona() {
  local puerto codigo
  puerto="$(docker compose port zammad-nginx 8080 | tail -1)"
  for _ in $(seq 1 90); do
    codigo="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://$puerto/api/v1/signshow" || true)"
    if [ "$codigo" = 200 ] &&
       docker compose ps --status running --services | grep -qx zammad-scheduler &&
       docker compose ps --status running --services | grep -qx meshcentral; then
      return 0
    fi
    sleep 10
  done
  return 1
}

main "$@"
exit
