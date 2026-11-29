#!/usr/bin/env bash
# 运行数据库特性自检 platform/db/feature_check.sql（在当前 Patroni 主库容器内执行，不需要宿主机 psql）
# 文档：psql https://www.postgresql.org/docs/current/app-psql.html  ·  docker compose exec https://docs.docker.com/reference/cli/docker/compose/exec/
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
# shellcheck source=lib/compose-ha.sh
source scripts/lib/compose-ha.sh
pg_exec psql -U postgres -d simple -v ON_ERROR_STOP=1 < platform/db/feature_check.sql
