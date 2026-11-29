#!/usr/bin/env bash
# =============================================================================
# 构建数据库镜像：simple/postgres（PG19 + PostGIS + pgvector；compose 的 patroni 镜像、迁移镜像、K8S CNPG 都 FROM 它）
# 用法：platform/db/build-images.sh   （已构建过时缓存命中，几秒完成）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
docker build -q -t simple/postgres:19-postgis3.7-pgvector0.8.7 "$HERE/images/postgres" >/dev/null
echo "database image ready"
