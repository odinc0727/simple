#!/usr/bin/env bash
# =============================================================================
# payment-adapter（C23）的独立 CI 入口（本地与 .github/workflows/svc-payment-adapter.yml 共用；只依赖 docker）
#   用法：services/payment-adapter/ci.sh [lint|test|build|all]（默认 all）
#   lint ：clang-format 格式检查 + Dockerfile build 阶段编译（-Wall -Wextra -Wpedantic，见 Makefile）
#   test ：Dockerfile test 阶段 —— tests/component_test.sh（黑盒：验签、报文校验、依赖不可用时的状态码与指标）
#   build：运行镜像 simple/payment-adapter:dev
# 本服务不依赖仓库内其他目录（事件格式见 contracts/events，代码里按 JSON 构造），构建上下文只有本目录。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"          # 仅用于读取根目录的格式规则（.clang-format、scripts/lib/format.sh）
# 格式检查：clang-format --dry-run --Werror（规则 = 仓库根 .clang-format，工具版本见 scripts/lib/format.sh、docs/formatting.md）
# shellcheck source=../../scripts/lib/format.sh
source "$REPO/scripts/lib/format.sh"
fmt_check() {
  local files; mapfile -t files < <(cd "$HERE" && find src tests -type f \( -name '*.c' -o -name '*.h' -o -name '*.cc' -o -name '*.cpp' -o -name '*.hpp' \) 2>/dev/null | sort)
  FMT_RULES_DIR="$REPO" fmt_clang check "$HERE" "${files[@]}"; echo "payment-adapter format (clang-format, ${#files[@]} files) ok"
}
lint()  { fmt_check; docker build -q --target build "$HERE" >/dev/null; echo "payment-adapter lint (compile) ok"; }
test_() { docker build --progress=plain --target test "$HERE" 2>&1 | grep -E 'PASS|FAIL' || true
          docker build -q --target test "$HERE" >/dev/null; echo "payment-adapter test ok"; }
build() { docker build -q -t simple/payment-adapter:dev "$HERE" >/dev/null; echo "payment-adapter image ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; build) build ;; all) lint; test_; build ;;
  *) echo "usage: $0 [lint|test|build|all]" >&2; exit 2 ;;
esac
