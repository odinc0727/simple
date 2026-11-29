#!/usr/bin/env bash
# =============================================================================
# CI 端到端冒烟（本地与 GitHub Actions 共用）：构建 → 一键启动 compose（含可观测性）→ 冒烟 / 对账 / 追踪校验
#   用法：scripts/ci/compose-smoke.sh            # 复用已在运行的环境（幂等）
#         scripts/ci/compose-smoke.sh --fresh    # 先 down -v 清空数据卷，模拟全新环境（CI 默认）
#         scripts/ci/compose-smoke.sh --down     # 结束后拆除并删除数据卷
# 依赖：docker（含 compose v2 ≥ 2.20：depends_on.required）、curl、python3 —— GitHub ubuntu-24.04 runner 自带
#   https://github.com/actions/runner-images/blob/main/images/ubuntu/Ubuntu2404-Readme.md
# 失败时打印各容器状态与最近日志，便于在 CI 日志里直接定位。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
C=(docker compose -f deploy/compose/compose.yaml --profile obs)
fresh=false down=false
for a in "$@"; do
  case "$a" in --fresh) fresh=true ;; --down) down=true ;; *) echo "unknown arg: $a" >&2; exit 2 ;; esac
done
step() { printf '\n==> %s  (%s)\n' "$*" "$(date +%T)"; }
dump() {
  echo "::group::compose ps / logs (failure)"
  "${C[@]}" ps -a || true
  "${C[@]}" logs --no-color --tail=80 || true
  echo "::endgroup::"
}
on_exit() {
  local rc=$?
  if ((rc != 0)); then dump; fi
  if $down; then "${C[@]}" down -v --remove-orphans >/dev/null 2>&1 || true; fi
  exit "$rc"
}
trap on_exit EXIT

step "build bRPC base images (C++ services FROM these)"
docker build -q -t simple/brpc-base:1.18.0 platform/cpp/images/brpc-base
docker build -q -t simple/brpc-otel-base:1.18.0-otel1.30.0 platform/cpp/images/brpc-otel-base

if $fresh; then
  step "fresh: compose down -v"
  "${C[@]}" down -v --remove-orphans
fi

step "compose up (scripts/compose-up.sh --profile obs)"
scripts/compose-up.sh --profile obs

step "REST/gRPC smoke";       e2e/smoke.sh
step "GraphQL smoke";         e2e/smoke-graphql.sh
step "DB invariants";         scripts/db-check.sh
step "distributed tracing";   e2e/verify-tracing.sh
echo; echo "COMPOSE SMOKE OK"
