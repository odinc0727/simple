#!/usr/bin/env bash
# =============================================================================
# recommendation 服务的独立 CI 入口（本地与 .github/workflows/svc-recommendation.yml 共用；只依赖 docker）
#   用法：services/recommendation/ci.sh [lint|test|build|all]（默认 all）
#   lint ：clang-format 格式检查 + 编译（-Wall -Wextra，见 platform/cpp/cmake/brpc_service.cmake），即 Dockerfile 的 build 阶段
#   test ：Dockerfile 的 test 阶段 —— tests/component_test.sh 启动二进制做黑盒组件测试（不依赖其他服务）
#   build：运行镜像 simple/recommendation:dev
# 前提：本机已有 C++ 基础镜像 simple/brpc-otel-base（platform/cpp/build-images.sh 构建，首次约 20 分钟）。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SVC=recommendation
ctx=(--build-context contracts="$REPO/contracts/proto" --build-context platform-cpp="$REPO/platform/cpp")
docker image inspect simple/brpc-otel-base:1.18.0-otel1.30.0 >/dev/null 2>&1 || "$REPO/platform/cpp/build-images.sh"
# 格式检查：clang-format --dry-run --Werror（规则 = 仓库根 .clang-format，工具版本见 scripts/lib/format.sh、docs/formatting.md）
# shellcheck source=../../scripts/lib/format.sh
source "$REPO/scripts/lib/format.sh"
fmt_check() {
  local files; mapfile -t files < <(cd "$HERE" && find src tests -type f \( -name '*.c' -o -name '*.h' -o -name '*.cc' -o -name '*.cpp' -o -name '*.hpp' \) 2>/dev/null | sort)
  FMT_RULES_DIR="$REPO" fmt_clang check "$HERE" "${files[@]}"; echo "$SVC format (clang-format, ${#files[@]} files) ok"
}
lint()  { fmt_check; docker build -q --target build "${ctx[@]}" "$HERE" >/dev/null; echo "$SVC lint (compile) ok"; }
test_() { docker build --progress=plain --target test "${ctx[@]}" "$HERE" 2>&1 | grep -E 'PASS|FAIL|ERROR|error:' || true
          docker build -q --target test "${ctx[@]}" "$HERE" >/dev/null; echo "$SVC test ok"; }
build() { docker build -q -t simple/$SVC:dev "${ctx[@]}" "$HERE" >/dev/null; echo "$SVC image simple/$SVC:dev ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
