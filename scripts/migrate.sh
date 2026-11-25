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
#   DB_PASSWORD_<ROLE>（可选，如 DB_PASSWORD_ORDER_SVC）：迁移完成后把对应登录角色的密码设为该值。
#     迁移文件建角色时用的“密码 = 角色名”只是占位，由这一步覆盖；值来自 scripts/gen-secrets.py
#     （compose：deploy/compose/.env；K8S：Secret simple-secrets）。每次运行都会重设，因此轮换密码 =
#     改 .env / Secret 后重跑迁移并重启服务。ALTER ROLE：https://www.postgresql.org/docs/current/sql-alterrole.html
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

# ---- 设置服务登录角色密码 ----
# 密码经 psql 变量 :'pw' 传入（psql 负责按字面量转义），不拼接进 SQL 文本，避免注入；
# 只有标准输入 / -f 中的 SQL 才做变量替换（-c 不做），所以用 here-string。
#   https://www.postgresql.org/docs/current/app-psql.html#APP-PSQL-INTERPOLATION
set_pw=0
for var in $(compgen -e | grep '^DB_PASSWORD_' || true); do
    role="$(echo "${var#DB_PASSWORD_}" | tr '[:upper:]' '[:lower:]')"
    [[ "$role" =~ ^[a-z_][a-z0-9_]*$ ]] || { echo "WARN  $var: invalid role name, skipped"; continue; }
    if [[ "$(psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$role' AND rolcanlogin")" != "1" ]]; then
        echo "WARN  $var: login role $role not found, skipped"
        continue
    fi
    psql -v ON_ERROR_STOP=1 -q -v role="$role" -v pw="${!var}" <<< "ALTER ROLE :\"role\" PASSWORD :'pw';"
    set_pw=$((set_pw + 1))
done
echo "role passwords set: $set_pw"
