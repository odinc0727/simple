#!/usr/bin/env bash
# =============================================================================
# web（React 19 + Vite + Apollo Client）的独立 CI 入口（本地与 .github/workflows/svc-web.yml 共用；只依赖 docker）
#   用法：services/web/ci.sh [lint|test|build|all]（默认 all）
#   lint ：tsc --noEmit
#   test ：node --test test/（纯函数单测）+ vite build（生产构建能通过）
#   build：镜像 simple/web:dev（nginx 托管静态文件）
# 浏览器端到端（e2e/smoke.mjs，Puppeteer 驱动 Chromium 走完下单流程）需要整套环境，见 e2e/README.md。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
NODE_IMAGE=node:26.13.1-trixie-slim
node_run() { docker run --rm -e NPM_CONFIG_UPDATE_NOTIFIER=false -e PUPPETEER_SKIP_DOWNLOAD=1 -v "$HERE":/app -v simple-ci-node-web:/app/node_modules \
               -v simple-ci-web-dist:/app/dist -w /app "$NODE_IMAGE" sh -euc "$1"; }
deps='npm ci --no-audit --no-fund --no-update-notifier --loglevel=error >/dev/null'
lint()  { node_run "$deps && npx tsc -p tsconfig.json --noEmit"; echo "web lint ok"; }
test_() { node_run "$deps && node --test test/ && npx vite build --logLevel warn"; echo "web test ok"; }
build() { docker build -q -t simple/web:dev "$HERE" >/dev/null; echo "web image ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
