#!/usr/bin/env bash
# Arranca el proyecto completo. Es idempotente: se puede ejecutar siempre.
set -euo pipefail

cd "$(dirname "$0")"

# Docker Desktop en esta máquina tiene un credsStore roto. Usamos una
# configuración local solo para imágenes públicas. Si no se necesita, se puede
# borrar .docker/ y ejecutar docker compose directamente.
mkdir -p .docker
if [ ! -f .docker/config.json ]; then
  printf '{"auths":{}}\n' > .docker/config.json
fi
export DOCKER_CONFIG="$PWD/.docker"

if [ ! -f .env ]; then
  echo "No existe .env. Copiando .env.example -> .env"
  cp .env.example .env
  echo "Revisa .env antes de continuar (LLM_API_KEY, secretos, etc.)."
fi

echo "==> Construyendo y levantando servicios"
docker compose up -d --build

echo "==> Esperando a Postgres"
for _ in $(seq 1 30); do
  if docker compose exec -T postgres pg_isready -U "${POSTGRES_USER:-postgres}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "==> Migraciones"
docker compose exec -T backend alembic upgrade head

echo "==> Planes y prompt global"
docker compose exec -T backend python -m scripts.seed_plans

echo "==> Estado"
docker compose ps

echo
echo "Listo. Health:"
docker compose exec -T backend python -c \
  "import urllib.request; print(urllib.request.urlopen('http://localhost:3000/health', timeout=8).read().decode())"
echo
echo "QR (si falta vincular WhatsApp): ./qr.sh demo"
