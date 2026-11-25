#!/usr/bin/env bash
# 运行数据库特性自检 db/tests/feature_check.sql（在 postgres 容器内执行，不需要宿主机 psql）
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose -f deploy/compose/compose.yaml exec -T postgres \
    psql -U postgres -d simple -v ON_ERROR_STOP=1 < db/tests/feature_check.sql
