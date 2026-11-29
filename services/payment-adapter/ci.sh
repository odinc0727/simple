#!/usr/bin/env bash
# =============================================================================
# payment-adapter（C23）的独立 CI 入口（本地与 .github/workflows/svc-payment-adapter.yml 共用；只依赖 docker）
#   用法：services/payment-adapter/ci.sh [lint|test|build|all]（默认 all）
#   lint ：Dockerfile build 阶段编译（-Wall -Wextra -Wpedantic，见 Makefile）
#   test ：Dockerfile test 阶段 —— tests/component_test.sh（黑盒：验签、报文校验、依赖不可用时的状态码与指标）
#   build：运行镜像 simple/payment-adapter:dev
# 本服务不依赖仓库内其他目录（事件格式见 contracts/events，代码里按 JSON 构造），构建上下文只有本目录。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
lint()  { docker build -q --target build "$HERE" >/dev/null; echo "payment-adapter lint (compile) ok"; }
test_() { docker build --progress=plain --target test "$HERE" 2>&1 | grep -E 'PASS|FAIL' || true
          docker build -q --target test "$HERE" >/dev/null; echo "payment-adapter test ok"; }
build() { docker build -q -t simple/payment-adapter:dev "$HERE" >/dev/null; echo "payment-adapter image ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
