# shellcheck shell=bash
# =============================================================================
# 格式化工具的固定版本与调用方式（scripts/format.sh 与各服务 ci.sh 共用；被 source，不单独执行）
#   fmt_clang <fix|check> <挂载根目录> <相对文件...>   clang-format -i / --dry-run --Werror
#   fmt_ruff  <fix|check> <挂载根目录> <相对路径...>   ruff format / ruff format --check（规则取根目录 ruff.toml）
#   fmt_gofmt <fix|check> <挂载根目录> <相对目录...>   gofmt -w / gofmt -l（有输出即失败）
# 挂载根目录：仓库根或服务目录。服务目录里没有 .clang-format / ruff.toml，调用方把根目录的规则文件另行挂载
#   （FMT_RULES_DIR，默认等于挂载根目录）。
# =============================================================================
CLANG_FORMAT_VERSION=23.1.5      # PyPI clang-format 最新版（LLVM 23.1.x）
FMT_PY_IMAGE=python:3.15.2-slim-trixie
FMT_RUFF_IMAGE=ghcr.io/astral-sh/ruff:0.17.6
FMT_GO_IMAGE=golang:1.27.4-trixie

_fmt_user() { printf -- '--user %s:%s -e HOME=/tmp' "$(id -u)" "$(id -g)"; }

fmt_clang() {
  local mode="$1" root="$2"; shift 2
  [[ $# -gt 0 ]] || return 0
  local rules="${FMT_RULES_DIR:-$root}" args=(-i)
  [[ "$mode" == check ]] && args=(--dry-run --Werror)
  # shellcheck disable=SC2046
  docker run --rm $(_fmt_user) -v "$root":/src -v "$rules/.clang-format":/.clang-format:ro -w /src "$FMT_PY_IMAGE" sh -euc '
    pip install -q --disable-pip-version-check --user "clang-format==$0" >/dev/null 2>&1
    export PATH="$HOME/.local/bin:$PATH"
    cp /.clang-format /tmp/.clang-format
    clang-format --style=file:/tmp/.clang-format "$@"' "$CLANG_FORMAT_VERSION" "${args[@]}" "$@"
}

fmt_ruff() {
  local mode="$1" root="$2"; shift 2
  local rules="${FMT_RULES_DIR:-$root}" args=()
  [[ "$mode" == check ]] && args=(--check --diff)
  # shellcheck disable=SC2046
  docker run --rm $(_fmt_user) -v "$root":/src -v "$rules/ruff.toml":/ruff.toml:ro -w /src "$FMT_RUFF_IMAGE" \
    format --no-cache "${args[@]}" "$@"
}

fmt_gofmt() {
  local mode="$1" root="$2"; shift 2
  [[ $# -gt 0 ]] || return 0
  local flag=-w; [[ "$mode" == check ]] && flag=-l
  # shellcheck disable=SC2046
  docker run --rm $(_fmt_user) -v "$root":/src -w /src "$FMT_GO_IMAGE" sh -euc '
    out=$(gofmt '"$flag"' "$@"); if [ -n "$out" ]; then echo "gofmt: $out"; [ "'"$mode"'" = fix ] || exit 1; fi' _ "$@"
}
