#!/usr/bin/env bash
# =============================================================================
# 契约的 CI 入口（本地与 .github/workflows/contracts.yml 共用；只依赖 docker + git）
#   用法：contracts/ci.sh [lint|all]（两者相同，契约没有"构建"产物）
#   1. buf lint      STANDARD 规则（包名 = 目录、命名风格、枚举零值等）   https://buf.build/docs/lint/rules/
#   2. buf breaking  与基线比较，禁止破坏已发布契约（删字段 / 改类型 / 改编号 / 删 RPC …）
#                    https://buf.build/docs/breaking/rules/
#                    基线 = git 引用 BASE_REF（CI：PR 用目标分支的提交，push 用推送前的提交；本地默认 main）。
#                    基线提交里还没有 contracts/proto（首次引入）或引用不存在（浅克隆）时跳过并打印原因。
#   3. 生成代码是否最新  contracts/gen.sh --check（改了 .proto 却没重新生成 → 失败）
#   4. 事件 schema   events/schemas/*.schema.json 自身合法，events/examples 下的样例都能通过、删掉必填字段的反例都被拒（events/check.py）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BUF_IMAGE=bufbuild/buf:1.75.0
PY_IMAGE=python:3.15.2-slim-trixie
buf() { docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$REPO":/repo -w /repo/contracts "$BUF_IMAGE" "$@"; }
step() { printf -- '--> %s\n' "$*"; }

step "buf lint"
buf lint

base="${BASE_REF:-main}"
if ! sha="$(git -C "$REPO" rev-parse -q --verify "$base^{commit}" 2>/dev/null)"; then
  echo "    buf breaking skipped: baseline ref '$base' not found (shallow clone? set BASE_REF / fetch-depth: 0)"
elif ! git -C "$REPO" cat-file -e "$sha:contracts/proto" 2>/dev/null; then
  echo "    buf breaking skipped: baseline $sha has no contracts/proto"
else
  step "buf breaking --against $base ($sha)"
  # buf 直接读取本地 .git 中该提交的文件：https://buf.build/docs/reference/inputs/#git
  buf breaking --against "/repo/.git#ref=$sha,subdir=contracts/proto"
fi

step "generated Go code is up to date"
"$HERE/gen.sh" --check

if [[ -f "$HERE/events/check.py" ]]; then
  step "event schemas + examples"
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$HERE/events":/events:ro -w /events "$PY_IMAGE" \
    sh -euc 'pip install -q --disable-pip-version-check --target /tmp/py -r requirements.txt >/dev/null && PYTHONPATH=/tmp/py python check.py'
fi
echo "contracts ok"
