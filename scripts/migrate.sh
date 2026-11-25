#!/usr/bin/env bash
# =============================================================================
# 极简 SQL 迁移执行器（在 compose 的 migrate 一次性容器中运行）
#
# - 按文件名顺序执行 db/migrations/*.sql
# - 已执行的版本记录在 public.schema_migrations，重复运行是幂等的
# - 每个文件在单个事务中执行（psql --single-transaction），失败整体回滚
#
# 环境变量（libpq 标准变量，https://www.postgresql.org/docs/current/libpq-envars.html）：
#   PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE
# 选择自研执行器而非 Flyway/golang-migrate 的原因：零额外依赖，便于在文档中逐行解释；
# 需要更强功能时可替换为 https://github.com/golang-migrate/migrate 。
# =============================================================================
set -euo pipefail
DIR="${MIGRATIONS_DIR:-/migrations}"

until pg_isready -q; do echo "waiting for postgres..."; sleep 1; done

psql -v ON_ERROR_STOP=1 -q <<'SQL'
CREATE TABLE IF NOT EXISTS public.schema_migrations (
    version    text PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
);
SQL

for f in $(ls "$DIR"/*.sql | sort); do
    v="$(basename "$f" .sql)"
    if [[ "$(psql -tAc "SELECT 1 FROM public.schema_migrations WHERE version = '$v'")" == "1" ]]; then
        echo "skip  $v"
        continue
    fi
    echo "apply $v"
    # 迁移文件与版本记录在同一事务中
    { cat "$f"; echo; echo "RESET ROLE; INSERT INTO public.schema_migrations(version) VALUES ('$v');"; } \
        | psql -v ON_ERROR_STOP=1 -q --single-transaction
done
echo "migrations done"
