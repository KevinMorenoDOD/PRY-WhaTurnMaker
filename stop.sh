#!/usr/bin/env bash
# Detiene el proyecto sin borrar datos.
set -euo pipefail

cd "$(dirname "$0")"
export DOCKER_CONFIG="${DOCKER_CONFIG:-$PWD/.docker}"
docker compose down
