#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "Starting PostgreSQL..."
docker compose up -d db

echo "Waiting for PostgreSQL health check..."
until [ "$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}starting{{end}}' "$(docker compose ps -q db)")" = "healthy" ]; do
  sleep 1
done

echo "Running migrations..."
docker compose run --rm migrate

echo "PostgreSQL is ready for SwiftAssistant."
