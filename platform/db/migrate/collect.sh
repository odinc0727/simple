#!/usr/bin/env bash
# =============================================================================
# 把各 owner 的迁移目录汇总成迁移执行器需要的目录结构：
#   <out>/platform/  ← platform/db/migrations
#   <out>/<svc>/     ← services/<svc>/migrations（只收有 ledger.conf 的服务；没有数据的服务没有迁移目录）
# 用法：platform/db/migrate/collect.sh <out> [--baseline-only]
#   --baseline-only：只收冻结基线（版本号 <= 0026），test-migrations.sh 用它验证“基线 == 旧迁移”。
# =============================================================================
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
out="${1:?usage: collect.sh <out> [--baseline-only]}"
baseline_only=false; [[ "${2:-}" == --baseline-only ]] && baseline_only=true
mkdir -p "$out"
copy() {   # $1 = 源目录，$2 = owner 名
  mkdir -p "$out/$2"
  cp "$1/ledger.conf" "$out/$2/"
  for f in "$1"/*.sql; do
    [[ -e "$f" ]] || continue
    v="$(basename "$f")"
    if $baseline_only && (( 10#${v:0:4} > 26 )); then continue; fi
    cp "$f" "$out/$2/"
  done
}
copy "$REPO/platform/db/migrations" platform
for d in "$REPO"/services/*/migrations; do
  [[ -f "$d/ledger.conf" ]] || continue
  copy "$d" "$(basename "$(dirname "$d")")"
done
