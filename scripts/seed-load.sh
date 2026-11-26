#!/usr/bin/env bash
# =============================================================================
# 生成并加载“接近真实电商”的数据集（tools/seed/gen_dataset.py → COPY 批量导入 → 校验 → VACUUM ANALYZE）
#   用法：scripts/seed-load.sh [--scale small|medium|large] [--target compose|k8s] [--end 2026-11-26T10:00:00Z] [--jobs 4]
#   默认：--scale medium --target compose；--end 缺省为当前时间取整到小时（同一 --end 生成的数据完全相同）
# 前提：迁移已执行到 0023（类目树）；compose 栈或 K8S（CNPG）已就绪。只能加载一次（检测到已有生成数据会退出）。
# 产物：
#   /tmp/simple-seed-<scale>-<end>/   生成的 COPY 文件（medium 约 2 GB，可删；不入库）
#   loadtest/data/hot.json             压测用的热门商品 / 客户样本（k6 读取；.gitignore 已排除）
# 文档：COPY https://www.postgresql.org/docs/19/sql-copy.html
#       大批量导入建议 https://www.postgresql.org/docs/19/populate.html
#       session_replication_role（导入时跳过触发器与外键检查，导入后由 db/seed/verify.sql 全量校验）
#         https://www.postgresql.org/docs/19/runtime-config-client.html#GUC-SESSION-REPLICATION-ROLE
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
scale=medium target=compose end="" jobs=4
while (($#)); do
  case "$1" in
    --scale) scale=$2; shift 2 ;;
    --target) target=$2; shift 2 ;;
    --end) end=$2; shift 2 ;;
    --jobs) jobs=$2; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$end" ]] || end="$(date -u +%Y-%m-%dT%H:00:00Z)"
OUT="/tmp/simple-seed-$scale-${end//:/}"

case "$target" in
  compose)
    # shellcheck source=lib/compose-ha.sh
    source scripts/lib/compose-ha.sh
    psql_() { pg_exec psql -U postgres -d simple -v ON_ERROR_STOP=1 -q "$@"; } ;;
  k8s)
    NS=${NS:-simple}
    PRIMARY="$(kubectl -n "$NS" get cluster postgres -o jsonpath='{.status.currentPrimary}')"
    psql_() { kubectl -n "$NS" exec -i "$PRIMARY" -c postgres -- psql -U postgres -d simple -v ON_ERROR_STOP=1 -q "$@"; } ;;
  *) echo "--target must be compose or k8s" >&2; exit 2 ;;
esac
step() { printf '\n==> %s  (%s)\n' "$*" "$(date +%T)"; }
t_all=$SECONDS

# 生成数据的特征：商品 SKU1000xxxx、客户邮箱 @mail.example.org。任一存在都说明加载过（含中途失败的部分加载），
# COPY 不是幂等的，只能从全新数据库重来（scripts/ci/compose-smoke.sh --fresh 或 compose down -v）。
loaded="$(psql_ -At -c "SELECT (SELECT count(*) FROM catalog.products WHERE sku LIKE 'SKU%')
                             + (SELECT count(*) FROM (SELECT 1 FROM catalog.customers WHERE email LIKE '%@mail.example.org' LIMIT 1) x)" </dev/null)"
if ((loaded > 0)); then
  echo "dataset already (partially) loaded; start from a fresh database to reload" >&2; exit 1
fi

step "generate ($scale, end=$end) → $OUT"
t=$SECONDS
if [[ -f "$OUT/manifest.json" ]]; then echo "reuse existing files"; else python3 tools/seed/gen_dataset.py --scale "$scale" --end "$end" --out "$OUT"; fi
gen_s=$((SECONDS - t))
du -sh "$OUT"

step "monthly partitions for the history window"
months=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["months_back"])' "$OUT/manifest.json")
psql_ <<SQL
SET ROLE app_owner;
SELECT ops.ensure_monthly_partitions('order_svc.order_status_history', $months, 3);
SELECT ops.ensure_monthly_partitions('ops.outbox_archive', $months, 3);
SQL

step "COPY ($jobs parallel)"
t=$SECONDS
mapfile -t tables < <(python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
for name, t in sorted(m["tables"].items(), key=lambda kv: -kv[1]["rows"]):
    print(name + " " + ",".join(t["columns"]))' "$OUT/manifest.json")
load_one() {
  local name=$1 cols=$2 s=$SECONDS
  if [[ "$name" == analytics_svc.order_events_daily ]]; then
    # 按天汇总表的主键是 (day, event_type)：加载前环境里可能已有当天的真实事件（例如冒烟测试刚下过单），
    # 直接 COPY 会主键冲突。先 COPY 进临时表，再按主键累加合并。
    { echo "SET synchronous_commit = off;"
      echo "CREATE TEMP TABLE daily_in (LIKE $name INCLUDING DEFAULTS);"
      echo "COPY daily_in ($cols) FROM STDIN;"
      cat "$OUT/$name.tsv"
      printf '\\.\n'
      echo "INSERT INTO $name ($cols) SELECT $cols FROM daily_in
              ON CONFLICT (day, event_type) DO UPDATE
              SET events = $name.events + excluded.events, amount_cents = $name.amount_cents + excluded.amount_cents;"
    } | psql_
  else
    { echo "SET session_replication_role = replica; SET synchronous_commit = off;"
      echo "COPY $name ($cols) FROM STDIN;"
      cat "$OUT/$name.tsv"
      printf '\\.\n'; } | psql_
  fi
  printf '  %-36s %6ss\n' "$name" $((SECONDS - s))
}
pids=()
for entry in "${tables[@]}"; do
  load_one ${entry% *} ${entry#* } &
  pids+=($!)
  while (($(jobs -rp | wc -l) >= jobs)); do wait -n; done
done
for p in "${pids[@]}"; do wait "$p"; done
copy_s=$((SECONDS - t))

step "verify foreign keys and invariants (db/seed/verify.sql)"
t=$SECONDS
res="$(psql_ -At -F' | ' < db/seed/verify.sql)"
echo "$res"
if awk -F' \\| ' '$2 != 0 {bad=1} END {exit !bad}' <<<"$res"; then echo "VERIFY FAILED" >&2; exit 1; fi
verify_s=$((SECONDS - t))

step "VACUUM (ANALYZE) + refresh report.mv_daily_sales"
t=$SECONDS
psql_ -c "VACUUM (ANALYZE)" </dev/null
psql_ -c "SELECT report.refresh_daily_sales()" </dev/null
vac_s=$((SECONDS - t))

step "export loadtest/data/hot.json (k6 hot products / customers)"
mkdir -p loadtest/data
psql_ -At < db/seed/export-hot.sql > loadtest/data/hot.json
python3 - loadtest/data/hot.json <<'PY'
import json, sys
sys.path.insert(0, "tools/seed")
from catalog_data import LEAVES
p = sys.argv[1]
d = json.load(open(p))
words = set()
for meta in LEAVES.values():
    for it in meta["items"]:
        words.add(it)
        words.add(it[-2:])
d["keywords"] = sorted(words)
json.dump(d, open(p, "w"), ensure_ascii=False)
print({k: len(v) for k, v in d.items()})
PY

psql_ -c "SELECT ops.record_job('seed.load', 'succeeded', now() - make_interval(secs => $((SECONDS - t_all))), \
  (SELECT count(*)::int FROM order_svc.orders), 'scale=$scale end=$end generate=${gen_s}s copy=${copy_s}s verify=${verify_s}s vacuum=${vac_s}s')" </dev/null >/dev/null
echo
echo "SEED LOADED scale=$scale  generate=${gen_s}s copy=${copy_s}s verify=${verify_s}s vacuum_analyze=${vac_s}s total=$((SECONDS - t_all))s"
