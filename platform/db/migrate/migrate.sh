#!/usr/bin/env bash
# =============================================================================
# 按 owner 划分的 SQL 迁移执行器（compose 的 migrate 一次性容器 / K8S Job simple/migrate 中运行）
#
# 目录约定（容器内 MIGRATIONS_ROOT，默认 /migrations）：
#   /migrations/platform/          ← platform/db/migrations（平台：扩展、登录角色、catalog、ops）
#   /migrations/<service>/         ← services/<service>/migrations（每个服务只放自己 schema 的迁移）
#   每个目录里有 ledger.conf（schema=<该 owner 的 schema>），账本表为 <schema>.schema_migrations。
#
# 版本与执行顺序：
#   基线（文件名版本号 <= 0026）：由旧的单目录迁移 db/migrations/0001–0026 按 owner 拆分而来，冻结不改。
#     全新库：把所有 owner 的基线文件放在一起，按文件名全局排序执行（0001.1、0001.2 … 0026.3），
#             与旧迁移的执行顺序一致，结果与旧库相同（platform/db/test-migrations.sh 用 pg_dump 比较）。
#             全部完成后写入 public.schema_migrations 的 26 条旧版本号，让旧的迁移镜像在新库上也是空操作。
#     旧库：  public.schema_migrations 已有全部 26 条旧版本 → 只把基线文件登记（mode=baselined）到各 owner
#             的账本，不重新执行；public.schema_migrations 保留不动。只执行过一部分旧迁移的库拒绝处理
#             （先用旧镜像跑完，再升级）。
#   基线之后（>= 0027）：各 owner 独立编号、独立演进；先执行 platform，再按目录名顺序执行各服务。
#     平台迁移不得依赖任何服务的对象；服务迁移可依赖平台对象，用文件头声明：
#       -- requires: platform/0027_service_registry
#     执行器在执行前检查被依赖的版本已在对应账本中，否则报错退出。
#   每个文件与它的账本记录在同一事务中执行（psql --single-transaction），失败整体回滚，可重复运行（幂等）。
#   账本记录文件 sha256：已执行的文件内容被修改会报错（迁移只追加、不修改）。
#
# 用法：migrate.sh            执行全部待执行迁移
#       migrate.sh status     列出各 owner 账本
#   MIGRATE_ONLY="order inventory"  只执行这些服务（及 platform）基线之后的迁移，便于单个服务独立开发；
#                                   基线是一个整体，总是全部执行。
#
# 环境变量（libpq 标准变量，https://www.postgresql.org/docs/current/libpq-envars.html）：
#   PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE
#   DB_PASSWORD_<ROLE>（可选，如 DB_PASSWORD_ORDER_SVC）：迁移完成后把对应登录角色的密码设为该值。
#     迁移文件建角色时用的“密码 = 角色名”只是占位，由这一步覆盖；值来自 scripts/gen-secrets.py
#     （compose：deploy/compose/.env；K8S：Secret simple-secrets）。每次运行都会重设，因此轮换密码 =
#     改 .env / Secret 后重跑迁移并重启服务。ALTER ROLE：https://www.postgresql.org/docs/current/sql-alterrole.html
# 选择自研执行器而非 Flyway/golang-migrate 的原因：零额外依赖（只要 psql），并且需要“多账本 + 旧库自动基线”；
#   Flyway 的同类概念见 https://documentation.red-gate.com/fd/baseline-184127456.html 。
# =============================================================================
set -euo pipefail
ROOT="${MIGRATIONS_ROOT:-/migrations}"
LEGACY_FILE="${LEGACY_VERSIONS:-$(dirname "$0")/legacy-versions.txt}"
BASELINE_MAX=26          # 文件名版本号 <= 0026 的是冻结基线
PSQL=(psql -X -v ON_ERROR_STOP=1 -q)
# 只显示 WARNING 及以上（CREATE ... IF NOT EXISTS 的 NOTICE 每个文件都会出现，没有信息量）
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning"

log() { printf '%s\n' "$*"; }
die() { printf 'ERROR %s\n' "$*" >&2; exit 1; }
q()   { "${PSQL[@]}" -tA -c "$1"; }

# ---- owner 列表：platform 在前，其余按目录名排序 ----
owners=()
[[ -f "$ROOT/platform/ledger.conf" ]] || die "$ROOT/platform/ledger.conf not found"
owners+=(platform)
for d in "$ROOT"/*/; do
  o="$(basename "$d")"
  [[ "$o" == platform || ! -f "$d/ledger.conf" ]] && continue
  owners+=("$o")
done
declare -A SCHEMA
for o in "${owners[@]}"; do
  s="$(sed -n 's/^schema=\([a-z_][a-z0-9_]*\)$/\1/p' "$ROOT/$o/ledger.conf")"
  [[ -n "$s" ]] || die "$ROOT/$o/ledger.conf: missing or invalid schema="
  SCHEMA[$o]="$s"
done

version_of() { basename "$1" .sql; }
num_of()     { local v; v="$(version_of "$1")"; echo $((10#${v:0:4})); }
is_baseline() { (( $(num_of "$1") <= BASELINE_MAX )); }
sha_of()     { sha256sum "$1" | cut -d' ' -f1; }

ledger_ddl() {   # $1 = schema
  cat <<SQL
CREATE SCHEMA IF NOT EXISTS "$1" AUTHORIZATION app_owner;
CREATE TABLE IF NOT EXISTS "$1".schema_migrations (
    version    text PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now(),
    mode       text NOT NULL DEFAULT 'applied' CHECK (mode IN ('applied', 'baselined')),
    sha256     text NOT NULL
);
COMMENT ON TABLE "$1".schema_migrations IS '迁移账本（platform/db/migrate/migrate.sh）；mode=baselined 表示旧库升级时登记、未重新执行';
SQL
}

# ---- 读取各账本已有记录：APPLIED["owner/version"]=sha256 ----
declare -A APPLIED
load_ledgers() {
  APPLIED=()
  local o s v h
  for o in "${owners[@]}"; do
    s="${SCHEMA[$o]}"
    [[ "$(q "SELECT to_regclass('\"$s\".schema_migrations') IS NOT NULL")" == t ]] || continue
    while IFS='|' read -r v h; do
      [[ -n "$v" ]] && APPLIED["$o/$v"]="$h"
    done < <(q "SELECT version, sha256 FROM \"$s\".schema_migrations")
  done
}

check_requires() {   # $1 = file
  local req ro rv
  while read -r req; do
    ro="${req%%/*}"; rv="${req#*/}"
    [[ -n "${SCHEMA[$ro]:-}" ]] || die "$1 requires unknown owner '$ro'"
    [[ -n "${APPLIED[$ro/$rv]:-}" ]] || die "$1 requires $ro/$rv, which is not applied (platform runs first; check the version name)"
  done < <(sed -n 's/^-- requires:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$1")
}

apply() {   # $1 = owner, $2 = file
  local o="$1" f="$2" v s h
  v="$(version_of "$f")"; s="${SCHEMA[$o]}"; h="$(sha_of "$f")"
  if [[ -n "${APPLIED[$o/$v]:-}" ]]; then
    [[ "${APPLIED[$o/$v]}" == "$h" ]] || die "$o/$v was already applied but the file changed (sha256 ${APPLIED[$o/$v]:0:12} -> ${h:0:12}); add a new migration instead"
    return 0
  fi
  check_requires "$f"
  log "apply $o/$v"
  # 迁移文件、账本表（首次时创建）与账本记录在同一事务中；RESET ROLE 撤销文件里的 SET ROLE app_owner
  { cat "$f"; printf '\nRESET ROLE;\n'; ledger_ddl "$s"
    printf "INSERT INTO \"%s\".schema_migrations (version, mode, sha256) VALUES ('%s', 'applied', '%s');\n" "$s" "$v" "$h"
  } | "${PSQL[@]}" --single-transaction
  APPLIED["$o/$v"]="$h"
}

status() {
  local o s
  for o in "${owners[@]}"; do
    s="${SCHEMA[$o]}"
    log "== $o ($s.schema_migrations)"
    if [[ "$(q "SELECT to_regclass('\"$s\".schema_migrations') IS NOT NULL")" == t ]]; then
      "${PSQL[@]}" -c "SELECT version, mode, applied_at FROM \"$s\".schema_migrations ORDER BY version"
    else
      log "   (no ledger yet)"
    fi
  done
}

until pg_isready -q; do echo "waiting for postgres..."; sleep 1; done
if [[ "${1:-}" == status ]]; then status; exit 0; fi

# ---- 旧库检测 ----
mapfile -t LEGACY < <(grep -v '^\s*\(#\|$\)' "$LEGACY_FILE")
(( ${#LEGACY[@]} == 26 )) || die "$LEGACY_FILE must list the 26 legacy versions"
legacy_list="$(printf "'%s'," "${LEGACY[@]}")"; legacy_list="${legacy_list%,}"
legacy_n=0
if [[ "$(q "SELECT to_regclass('public.schema_migrations') IS NOT NULL")" == t ]]; then
  legacy_n="$(q "SELECT count(*) FROM public.schema_migrations WHERE version IN ($legacy_list)")"
fi
if (( legacy_n > 0 && legacy_n < 26 )); then
  die "public.schema_migrations has $legacy_n of the 26 legacy versions: finish them with the previous migrate image first"
fi

load_ledgers

# ---- 基线 ----
if (( legacy_n == 26 )); then
  # 旧库：只登记，不执行
  for o in "${owners[@]}"; do
    s="${SCHEMA[$o]}"; sql=""; n=0
    for f in "$ROOT/$o"/*.sql; do
      [[ -e "$f" ]] && is_baseline "$f" || continue
      v="$(version_of "$f")"
      [[ -n "${APPLIED[$o/$v]:-}" ]] && continue
      sql+="INSERT INTO \"$s\".schema_migrations (version, mode, sha256) VALUES ('$v', 'baselined', '$(sha_of "$f")');"$'\n'
      n=$((n + 1))
    done
    if (( n > 0 )); then
      { ledger_ddl "$s"; printf '%s' "$sql"; } | "${PSQL[@]}" --single-transaction
      log "baseline $o: $n legacy migrations recorded in $s.schema_migrations (not re-executed)"
    fi
  done
  load_ledgers
else
  # 全新库（或上次中途失败）：全部 owner 的基线文件按文件名全局排序执行
  while IFS=$'\t' read -r _ o f; do
    apply "$o" "$f"
  done < <(for o in "${owners[@]}"; do
             for f in "$ROOT/$o"/*.sql; do
               [[ -e "$f" ]] && is_baseline "$f" && printf '%s\t%s\t%s\n' "$(basename "$f")" "$o" "$f"
             done
           done | LC_ALL=C sort)
  # 让旧的迁移镜像在新库上也是空操作
  { printf 'CREATE TABLE IF NOT EXISTS public.schema_migrations (version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());\n'
    printf "COMMENT ON TABLE public.schema_migrations IS '旧的单目录迁移账本（0001–0026），只读保留；新账本见各 schema 的 schema_migrations';\n"
    for v in "${LEGACY[@]}"; do printf "INSERT INTO public.schema_migrations (version) VALUES ('%s') ON CONFLICT DO NOTHING;\n" "$v"; done
  } | "${PSQL[@]}" --single-transaction
fi

# ---- 已执行（或已登记）的文件不得被修改：逐个比较 sha256（包括冻结基线）----
for o in "${owners[@]}"; do
  for f in "$ROOT/$o"/*.sql; do
    [[ -e "$f" ]] || continue
    v="$(version_of "$f")"; h="${APPLIED[$o/$v]:-}"
    [[ -z "$h" || "$h" == "$(sha_of "$f")" ]] \
      || die "$o/$v was already applied but the file changed (sha256 ${h:0:12} -> $(sha_of "$f" | cut -c1-12)); add a new migration instead"
  done
done

# ---- 基线之后：platform 先，服务按目录名 ----
only=" ${MIGRATE_ONLY:-} "
for o in "${owners[@]}"; do
  if [[ -n "${MIGRATE_ONLY:-}" && "$o" != platform && "$only" != *" $o "* ]]; then
    log "skip  $o (MIGRATE_ONLY)"; continue
  fi
  for f in "$ROOT/$o"/*.sql; do
    [[ -e "$f" ]] || continue
    is_baseline "$f" && continue
    apply "$o" "$f"
  done
done
log "migrations done"

# ---- 设置服务登录角色密码 ----
# 密码经 psql 变量 :'pw' 传入（psql 负责按字面量转义），不拼接进 SQL 文本，避免注入；
# 只有标准输入 / -f 中的 SQL 才做变量替换（-c 不做），所以用 here-string。
#   https://www.postgresql.org/docs/current/app-psql.html#APP-PSQL-INTERPOLATION
set_pw=0
for var in $(compgen -e | grep '^DB_PASSWORD_' || true); do
  role="$(echo "${var#DB_PASSWORD_}" | tr '[:upper:]' '[:lower:]')"
  [[ "$role" =~ ^[a-z_][a-z0-9_]*$ ]] || { echo "WARN  $var: invalid role name, skipped"; continue; }
  if [[ "$(q "SELECT 1 FROM pg_roles WHERE rolname = '$role' AND rolcanlogin")" != "1" ]]; then
    echo "WARN  $var: login role $role not found, skipped"
    continue
  fi
  "${PSQL[@]}" -v role="$role" -v pw="${!var}" <<< "ALTER ROLE :\"role\" PASSWORD :'pw';"
  set_pw=$((set_pw + 1))
done
echo "role passwords set: $set_pw"
