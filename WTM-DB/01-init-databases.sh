#!/bin/bash
# Crea las dos bases y sus usuarios: app (datos del negocio) y evolution.
set -euo pipefail

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER app WITH PASSWORD '${APP_DB_PASSWORD}';
    CREATE DATABASE app OWNER app;
    CREATE USER evolution WITH PASSWORD '${EVOLUTION_DB_PASSWORD}';
    CREATE DATABASE evolution OWNER evolution;
EOSQL

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname app <<-EOSQL
    GRANT ALL ON SCHEMA public TO app;
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO app;
EOSQL

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname evolution <<-EOSQL
    GRANT ALL ON SCHEMA public TO evolution;
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO evolution;
EOSQL
