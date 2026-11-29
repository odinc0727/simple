#!/usr/bin/env bash
# =============================================================================
# bff（Node.js 26 + TypeScript 7 + GraphQL）的独立 CI 入口（本地与 .github/workflows/svc-bff.yml 共用；只依赖 docker）
#   用法：services/bff/ci.sh [lint|test|build|all]（默认 all）
#   lint ：tsc --noEmit（strict）                       https://www.typescriptlang.org/tsconfig/
#   test ：node --test test/（原生 TS 类型擦除，无需编译）  https://nodejs.org/api/test.html
#   build：镜像 simple/bff:dev（命名上下文 contracts = contracts/proto，运行时加载 .proto）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
NODE_IMAGE=node:26.13.1-trixie-slim
# node_modules 放在命名卷里（root 属主），不写进工作区
node_run() { docker run --rm -e NPM_CONFIG_UPDATE_NOTIFIER=false -v "$HERE":/app -v simple-ci-node-bff:/app/node_modules -w /app "$NODE_IMAGE" sh -euc "$1"; }
deps='npm ci --no-audit --no-fund --no-update-notifier --loglevel=error >/dev/null'
lint()  { node_run "$deps && npx tsc -p tsconfig.json --noEmit"; echo "bff lint ok"; }
test_() { node_run "$deps && node --test test/"; echo "bff test ok"; }
build() { docker build -q -t simple/bff:dev --build-context contracts="$REPO/contracts/proto" "$HERE" >/dev/null; echo "bff image ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
