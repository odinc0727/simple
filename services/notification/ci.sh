#!/usr/bin/env bash
# =============================================================================
# notification（Python 3.15）的独立 CI 入口（本地与 .github/workflows/svc-notification.yml 共用；只依赖 docker）
#   用法：services/notification/ci.sh [lint|test|build|all]（默认 all）
#   lint ：ruff check（规则见仓库根 ruff.toml，本目录 pyproject.toml 继承）  https://docs.astral.sh/ruff/
#   test ：Dockerfile test 阶段（unittest，依赖与生产镜像同一层安装）     https://docs.python.org/3/library/unittest.html
#   build：运行镜像 simple/notification:dev
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
lint()  { docker run --rm --user "$(id -u):$(id -g)" -v "$HERE":/src:ro -v "$REPO/ruff.toml":/ruff.toml:ro -w /src \
            ghcr.io/astral-sh/ruff:0.17.6 check --no-cache .; echo "notification lint ok"; }
test_() { docker build --progress=plain --target test "$HERE" 2>&1 | grep -E '\.\.\. (ok|FAIL|ERROR)|^#[0-9]+ [0-9.]+ (Ran|OK|FAILED)' || true
          docker build -q --target test "$HERE" >/dev/null; echo "notification test ok"; }
build() { docker build -q -t simple/notification:dev "$HERE" >/dev/null; echo "notification image ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
