#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "Stopping containers and removing the PostgreSQL volume..."
docker compose down -v

echo "Recreating PostgreSQL and applying migrations..."
"$ROOT_DIR/scripts/bootstrap-postgres.sh"
