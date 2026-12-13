#!/usr/bin/env bash
# Genera el QR de una instancia y lo copia a la raíz del proyecto.
# Uso: ./qr.sh demo
set -euo pipefail

cd "$(dirname "$0")"
INSTANCE="${1:-demo}"
export DOCKER_CONFIG="${DOCKER_CONFIG:-$PWD/.docker}"

mkdir -p .docker
if [ ! -f .docker/config.json ]; then
  printf '{"auths":{}}\n' > .docker/config.json
fi

CONTAINER_ID="$(docker compose ps -q backend)"
if [ -z "$CONTAINER_ID" ]; then
  echo "El backend no está arrancado. Ejecuta ./start.sh primero."
  exit 1
fi

set +e
docker compose exec -T backend python -m scripts.show_qr \
  --instance "$INSTANCE" --output "/tmp/${INSTANCE}-qr.png"
STATUS=$?
set -e

if [ "$STATUS" -eq 2 ]; then
  echo "La instancia ya está conectada. No hace falta QR."
  exit 0
fi
if [ "$STATUS" -ne 0 ]; then
  echo "No se pudo generar el QR (código $STATUS)."
  exit "$STATUS"
fi

docker cp "${CONTAINER_ID}:/tmp/${INSTANCE}-qr.png" "./${INSTANCE}-qr.png"
echo
echo "QR guardado en: $PWD/${INSTANCE}-qr.png"
echo "Ábrelo con: xdg-open $PWD/${INSTANCE}-qr.png"
