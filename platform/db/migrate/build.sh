#!/usr/bin/env bash
# 构建迁移镜像 simple/migrate:dev（汇总 platform 与各服务的迁移目录作为构建上下文）
#   用法：platform/db/migrate/build.sh [tag]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
tag="${1:-simple/migrate:dev}"
ctx="$(mktemp -d)"; trap 'rm -rf "$ctx"' EXIT
"$HERE/collect.sh" "$ctx/migrations"
cp "$HERE/migrate.sh" "$HERE/legacy-versions.txt" "$HERE/Dockerfile" "$ctx/"
docker build -q -t "$tag" "$ctx" >/dev/null
echo "migrate image $tag ok"
