#!/usr/bin/env bash
# =============================================================================
# 迁移执行器测试（scripts/ci/unit.sh 与 .github/workflows/platform.yml 调用；只依赖 docker + git）
# 每个场景一个独立的 PostgreSQL 容器（角色是集群级对象，不能共用一个实例）：
#   A 旧库升级  旧执行器跑旧的 0001–0026（取自 LEGACY_COMMIT）→ dump L；新执行器升级 → dump U；再跑一次必须无操作
#   B 全新基线  新执行器只跑冻结基线 → dump FB；要求 FB == L（拆分没有改变任何对象、权限、注释）；
#               再用旧执行器跑一遍，必须全部 skip（旧镜像在新库上是空操作）
#   C 全新全量  新执行器跑全部迁移 → dump F；要求 F == U（全新库与旧库升级后结构一致）；
#               跑 feature_check.sql（业务函数自检）与 boundary-check.sql（服务边界检查，必须 0 违规）
#   D 半旧库    旧执行器只跑了 0001–0010 → 新执行器必须拒绝
# 比较内容：pg_dump --schema-only（排除各账本表；去掉 pg_dump 每次随机的 \restrict 行）+ 角色属性与成员关系。
#   pg_dump：https://www.postgresql.org/docs/current/app-pgdump.html
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
IMAGE=simple/postgres:19-postgis3.7-pgvector0.8.7
LEGACY_COMMIT="${LEGACY_COMMIT:-5df55ab}"     # 最后一个使用单目录 db/migrations 的提交
work="$(mktemp -d)"; chmod 755 "$work"
net="simple-migtest-$$"
cleanup() {
  docker rm -f "$net-a" "$net-b" "$net-c" "$net-d" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

docker image inspect "$IMAGE" >/dev/null 2>&1 || docker build -q -t "$IMAGE" "$REPO/platform/db/images/postgres" >/dev/null

# ---- 准备：旧迁移（git 历史）、新迁移（全量 / 只基线）----
git -C "$REPO" cat-file -e "$LEGACY_COMMIT^{commit}" 2>/dev/null \
  || fail "legacy commit $LEGACY_COMMIT not in history (CI: actions/checkout with fetch-depth: 0)"
mkdir -p "$work/legacy"
git -C "$REPO" archive "$LEGACY_COMMIT" db/migrations scripts/migrate.sh | tar -x -C "$work/legacy"
mkdir -p "$work/legacy-partial"
cp "$work/legacy/db/migrations"/00{01,02,03,04,05,06,07,08,09,10}_*.sql "$work/legacy-partial/"
"$HERE/migrate/collect.sh" "$work/full"
"$HERE/migrate/collect.sh" "$work/base" --baseline-only
cp "$HERE/migrate/migrate.sh" "$HERE/migrate/legacy-versions.txt" "$work/"
cp "$HERE/feature_check.sql" "$work/"
[[ -f "$HERE/boundary-check.sql" ]] && cp "$HERE/boundary-check.sql" "$work/"

docker network create "$net" >/dev/null
for x in a b c d; do
  docker run -d --name "$net-$x" --network "$net" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=simple "$IMAGE" \
    postgres -c shared_preload_libraries=pg_stat_statements >/dev/null
done
for x in a b c d; do
  for _ in $(seq 1 60); do
    docker exec "$net-$x" pg_isready -q -U postgres -d simple 2>/dev/null && break; sleep 1
  done
done
# 官方镜像初始化时会先起一个只监听 socket 的临时实例再重启；等到 TCP 可用
pgc() { local x="$1"; shift; docker run --rm --network "$net" -e PGHOST="$net-$x" -e PGUSER=postgres -e PGPASSWORD=test \
         -e PGDATABASE=simple -v "$work":/w -w /w "$IMAGE" "$@"; }
for x in a b c d; do
  for _ in $(seq 1 60); do pgc "$x" pg_isready -q && break; sleep 1; done
done

old_runner() { pgc "$1" env MIGRATIONS_DIR="/w/$2" bash /w/legacy/scripts/migrate.sh; }
new_runner() { pgc "$1" env MIGRATIONS_ROOT="/w/$2" LEGACY_VERSIONS=/w/legacy-versions.txt bash /w/migrate.sh; }
dump() {   # $1 = 实例，$2 = 输出名
  pgc "$1" sh -c 'pg_dump --schema-only --no-tablespaces --exclude-table="*.schema_migrations" simple' \
    | grep -v -E '^\\(un)?restrict ' > "$work/$2.sql"
  pgc "$1" psql -X -tA -c "
    SELECT r.rolname, r.rolsuper, r.rolinherit, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin, r.rolconnlimit,
           coalesce(array_to_string(r.rolconfig, ','), ''),
           coalesce((SELECT string_agg(g.rolname, ',' ORDER BY g.rolname) FROM pg_auth_members m
                       JOIN pg_roles g ON g.oid = m.roleid WHERE m.member = r.oid), '')
      FROM pg_roles r WHERE r.rolname !~ '^pg_' AND r.rolname <> 'postgres' ORDER BY 1" > "$work/$2.roles"
}
same() {   # $1 $2 = dump 名，$3 = 说明
  if diff -q <(sort "$work/$1.sql") <(sort "$work/$2.sql") >/dev/null && diff -q "$work/$1.roles" "$work/$2.roles" >/dev/null; then
    pass "$3 ($(grep -c . "$work/$1.sql") dump lines, $(wc -l < "$work/$1.roles") roles identical)"
  else
    diff <(sort "$work/$1.sql") <(sort "$work/$2.sql") | head -60 >&2 || true
    diff "$work/$1.roles" "$work/$2.roles" >&2 || true
    fail "$3"
  fi
}

echo "--> A: legacy 0001–0026 with the previous runner ($LEGACY_COMMIT)"
old_runner a legacy/db/migrations > "$work/a-legacy.log"
dump a legacy
echo "--> B: fresh database, frozen baseline only"
new_runner b base > "$work/b.log"
dump b fresh-base
same legacy fresh-base "baseline split == legacy migrations"
old_runner b legacy/db/migrations > "$work/b-old.log"
grep -q '^apply' "$work/b-old.log" && fail "previous runner re-applied migrations on a new database: $(grep '^apply' "$work/b-old.log" | head -3)"
pass "previous migrate image is a no-op on a new database ($(grep -c '^skip' "$work/b-old.log") skipped)"

if [[ -f "$work/boundary-check.sql" ]]; then
  # 检查本身要能发现问题：旧结构（基线）上必须报出跨服务依赖
  pgc b psql -X -tA -v ON_ERROR_STOP=1 -f /w/boundary-check.sql > "$work/b-boundary.log"
  grep -q . "$work/b-boundary.log" || fail "boundary-check.sql found nothing on the legacy schema (check is broken)"
  pass "boundary-check.sql flags the legacy schema: $(grep -c . "$work/b-boundary.log") violations ($(awk '{print $1}' "$work/b-boundary.log" | sort | uniq -c | awk '{printf "%s %s, ", $2, $1}' | sed 's/, $//'))"
  sed 's/^/       /' "$work/b-boundary.log"
fi

echo "--> A: upgrade the legacy database with the new runner"
new_runner a full > "$work/a-up.log"
grep -q '^baseline ' "$work/a-up.log" || fail "upgrade did not baseline the owner ledgers"
grep '^apply .*/00[01][0-9]\|^apply .*/002[0-6]' "$work/a-up.log" && fail "upgrade re-executed a legacy migration"
pass "legacy database baselined: $(grep -c '^baseline ' "$work/a-up.log") ledgers, $(grep -c '^apply ' "$work/a-up.log" || true) post-baseline migrations applied"
dump a upgraded
new_runner a full > "$work/a-again.log"
grep -q '^apply\|^baseline' "$work/a-again.log" && fail "second run was not a no-op"
pass "second run is a no-op"

echo "--> C: fresh database, all migrations"
new_runner c full > "$work/c.log"
dump c fresh-full
same upgraded fresh-full "fresh database == upgraded legacy database"
pgc c psql -X -q -v ON_ERROR_STOP=1 -f /w/feature_check.sql > "$work/c-feature.log" 2>&1 || { cat "$work/c-feature.log" >&2; fail "feature_check.sql"; }
pass "feature_check.sql"
if [[ -f "$work/boundary-check.sql" ]]; then
  pgc c psql -X -tA -v ON_ERROR_STOP=1 -f /w/boundary-check.sql > "$work/c-boundary.log" 2>&1 || { cat "$work/c-boundary.log" >&2; fail "boundary-check.sql errored"; }
  if grep -q . "$work/c-boundary.log"; then cat "$work/c-boundary.log" >&2; fail "service boundary violations"; fi
  pass "boundary-check.sql: 0 cross-service violations"
fi
# 账本：每个 owner 一份
pgc c bash -c 'MIGRATIONS_ROOT=/w/full LEGACY_VERSIONS=/w/legacy-versions.txt bash /w/migrate.sh status' > "$work/c-status.log"
pass "ledgers: $(grep -c '^== ' "$work/c-status.log") owners"

cp -r "$work/full" "$work/full-edited"
echo "-- edited after it was applied" >> "$work/full-edited/platform/0002_ops_common.sql"
if new_runner c full-edited > "$work/c-edit.log" 2>&1; then fail "runner accepted an edited, already-applied migration"; fi
grep -q 'was already applied but the file changed' "$work/c-edit.log" || { cat "$work/c-edit.log" >&2; fail "unexpected error for edited migration"; }
pass "editing an applied migration is detected (sha256)"

echo "--> D: partially migrated legacy database must be refused"
old_runner d legacy-partial > /dev/null
if new_runner d full > "$work/d.log" 2>&1; then fail "runner accepted a partially migrated legacy database"; fi
grep -q 'finish them with the previous migrate image' "$work/d.log" || { cat "$work/d.log" >&2; fail "unexpected error for partial legacy database"; }
pass "partially migrated legacy database refused"
echo "migration tests ok"
