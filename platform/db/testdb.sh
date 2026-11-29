#!/usr/bin/env bash
# =============================================================================
# 服务集成测试用的临时 PostgreSQL（只依赖 docker）：起一个容器，跑完全部迁移（平台 + 所有服务，与线上相同的执行器），
# 供 services/<svc>/ci.sh it 在同一 docker 网络里用该服务自己的登录角色连接 —— 这样集成测试同时验证了
# “本服务只靠自己的授权就能完成读写”（越权读别的服务的表会在这里直接报 permission denied）。
#   用法：platform/db/testdb.sh up <name>     # 打印容器名（= 网络名 = 主机名）；登录角色密码 = 角色名
#         platform/db/testdb.sh down <name>
#   迁移执行器：platform/db/migrate/README.md
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE=simple/postgres:19-postgis3.7-pgvector0.8.7
cmd="${1:?usage: testdb.sh up|down <name>}"; name="simple-testdb-${2:?name}"
case "$cmd" in
  down)
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker network rm "$name" >/dev/null 2>&1 || true ;;
  up)
    "$0" down "$2"
    docker image inspect "$IMAGE" >/dev/null 2>&1 || "$HERE/build-images.sh" >/dev/null
    work="$(mktemp -d)"; chmod 755 "$work"; trap 'rm -rf "$work"' EXIT
    "$HERE/migrate/collect.sh" "$work/m"
    cp "$HERE/migrate/migrate.sh" "$HERE/migrate/legacy-versions.txt" "$work/"
    chmod -R a+rX "$work"
    docker network create "$name" >/dev/null
    docker run -d --name "$name" --network "$name" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=simple "$IMAGE" >/dev/null
    for _ in $(seq 1 90); do
      docker run --rm --network "$name" -e PGPASSWORD=test "$IMAGE" pg_isready -q -h "$name" -U postgres -d simple && break
      sleep 1
    done
    docker run --rm --network "$name" -e PGHOST="$name" -e PGUSER=postgres -e PGPASSWORD=test -e PGDATABASE=simple \
      -e MIGRATIONS_ROOT=/w/m -e LEGACY_VERSIONS=/w/legacy-versions.txt -v "$work":/w:ro "$IMAGE" \
      bash /w/migrate.sh >"$work/migrate.log" 2>&1 || { cat "$work/migrate.log" >&2; exit 1; }
    echo "$name" ;;
  *) echo "usage: $0 up|down <name>" >&2; exit 2 ;;
esac
