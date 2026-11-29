#!/usr/bin/env bash
# =============================================================================
# 压测前给热卖商品补货（e2e/seed/sql/restock-hot.sql），原因见该文件头部注释。
#   用法：e2e/seed/seed-restock.sh [--target compose|k8s] [--min 5000]
# 每次多轮压测前执行一次即可；可重复执行（已满足的库存行不会改动）。之后重新导出 e2e/loadtest/data/hot.json。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT"
target=compose min=5000
while (($#)); do
  case "$1" in
    --target) target=$2; shift 2 ;;
    --min) min=$2; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[[ "$min" =~ ^[0-9]+$ ]] || { echo "--min must be a non-negative integer" >&2; exit 2; }
case "$target" in
  compose)
    # shellcheck source=lib/compose-ha.sh
    source scripts/lib/compose-ha.sh
    hot_customers=20000
    psql_() { pg_exec psql -U postgres -d simple -v ON_ERROR_STOP=1 -q "$@"; } ;;
  k8s)
    NS=${NS:-simple}
    PRIMARY="$(kubectl -n "$NS" get cluster postgres -o jsonpath='{.status.currentPrimary}')"
    hot_customers=10000   # hot.json 要放进 ConfigMap k6-hot（上限 1 MiB）
    psql_() { kubectl -n "$NS" exec -i "$PRIMARY" -c postgres -- psql -U postgres -d simple -v ON_ERROR_STOP=1 -q "$@"; } ;;
  *) echo "--target must be compose or k8s" >&2; exit 2 ;;
esac
psql_ -At -v min="$min" < e2e/seed/sql/restock-hot.sql >/dev/null
psql_ -At -c "SELECT 'restocked stock rows: ' || affected FROM ops.jobs WHERE job_name = 'inventory.restock' ORDER BY started_at DESC LIMIT 1" </dev/null
# export-hot.sql 只收“可售 >= 500”的商品；补货后热卖前 3000 都满足，重新导出让 k6 覆盖完整的热卖分布
mkdir -p e2e/loadtest/data
psql_ -At -v customers="$hot_customers" < e2e/seed/sql/export-hot.sql > e2e/loadtest/data/hot.json
python3 e2e/seed/hot_keywords.py e2e/loadtest/data/hot.json
