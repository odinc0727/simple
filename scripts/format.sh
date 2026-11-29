#!/usr/bin/env bash
# =============================================================================
# 全仓代码格式化 / 格式检查（只依赖 docker；规则文件在仓库根目录，说明见 docs/formatting.md）
#   用法：scripts/format.sh          就地格式化
#         scripts/format.sh --check  只检查（scripts/ci/lint.sh 调用；有差异时列出文件并以 1 退出）
#   C / C++   clang-format（.clang-format：Google 风格，8 空格缩进，行宽 120）
#             https://clang.llvm.org/docs/ClangFormatStyleOptions.html
#   Python    ruff format（ruff.toml：indent-width = 8，line-length = 120）  https://docs.astral.sh/ruff/formatter/
#   Go        gofmt（固定用 tab 缩进，不可配置；.editorconfig 让编辑器按 8 列显示 tab）
#             https://go.dev/doc/effective_go#formatting
# 范围：受版本控制的源文件；生成代码（contracts/gen）、第三方代码与 node_modules 不在其中。
# 各服务的 services/<name>/ci.sh lint 只检查本服务目录（同一套规则文件与工具版本，见 scripts/lib/format.sh）。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/format.sh
source scripts/lib/format.sh
mode=fix; [[ "${1:-}" == "--check" ]] && mode=check

mapfile -t cfiles < <(git ls-files '*.c' '*.h' '*.cc' '*.cpp' '*.hpp' '*.hh' | grep -vE '(^|/)(node_modules|third_party|vendor)/|^contracts/gen/')
mapfile -t pyfiles < <(git ls-files '*.py' | grep -vE '(^|/)(node_modules|third_party|vendor)/')
mapfile -t gomods < <(git ls-files '*go.mod' | grep -v '^contracts/gen/' | xargs -n1 dirname)
rc=0
fmt_clang "$mode" "$ROOT" "${cfiles[@]}" || rc=1
fmt_ruff "$mode" "$ROOT" "${pyfiles[@]}" || rc=1
fmt_gofmt "$mode" "$ROOT" "${gomods[@]}" || rc=1
if [[ $rc -ne 0 ]]; then echo "FORMAT CHECK FAILED (run scripts/format.sh)"; exit 1; fi
echo "format $mode ok (${#cfiles[@]} C/C++ files, ${#pyfiles[@]} Python files, ${#gomods[@]} Go modules)"
