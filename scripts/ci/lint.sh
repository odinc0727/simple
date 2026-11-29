#!/usr/bin/env bash
# =============================================================================
# 全仓静态检查（本地与 .github/workflows/platform.yml 共用；只依赖 docker，工具全部以固定版本镜像运行）
#   用法：scripts/ci/lint.sh
# 每个服务的检查由它自己的 services/<name>/ci.sh lint 完成（各服务的 CI workflow 只跑自己的那一份）；
# 这里依次调用全部服务，再加上不属于任何服务的部分：
#   契约：    contracts/ci.sh lint（buf lint + buf breaking + 生成代码是否最新 + 事件 schema）
#   平台库：  platform/go 的 gofmt + go vet（GOWORK=off，独立 module）
#   Python：  ruff check（scripts、e2e、deploy/alert-sink；配置见 ruff.toml）  https://docs.astral.sh/ruff/
#   Shell：   shellcheck -S warning（全部 .sh）                             https://www.shellcheck.net/
#   Actions： actionlint（含内嵌 run 脚本的 shellcheck）                    https://github.com/rhysd/actionlint
#   K8S：     kustomize build 全部入口能渲染（若本机有 kustomize）
#   文档：    Markdown 相对链接与锚点（scripts/check-links.py --offline，宿主机 python3，仅标准库）
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
GO_IMAGE=golang:1.27.4-trixie
U=(--user "$(id -u):$(id -g)" -e HOME=/tmp)
step() { printf '\n==> %s\n' "$*"; }

step "contracts: buf lint / breaking / generated code / event schemas"
contracts/ci.sh lint

step "services: services/<name>/ci.sh lint"
for svc in services/*/; do
  "${svc}ci.sh" lint
done

step "platform/go: gofmt + go vet (独立 module)"
docker run --rm -e GOWORK=off -e GOFLAGS=-buildvcs=false -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache \
  -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache -v "$ROOT/platform/go":/src:ro -w /src "$GO_IMAGE" \
  sh -euc 'out=$(gofmt -l .); [ -z "$out" ] || { echo "gofmt needed: $out"; exit 1; }; go vet ./...'
for m in platform/db/*/go.mod; do
  [[ -f "$m" ]] || continue
  m="$(dirname "$m")"
  docker run --rm -e GOWORK=off -e GOFLAGS=-buildvcs=false -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache \
    -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache -v "$ROOT":/repo:ro -w "/repo/$m" "$GO_IMAGE" \
    sh -euc 'out=$(gofmt -l .); [ -z "$out" ] || { echo "gofmt needed: $out"; exit 1; }; go vet ./...'
  echo "    $m ok"
done

step "Python: ruff check (scripts, e2e, deploy/alert-sink)"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src ghcr.io/astral-sh/ruff:0.17.6 check --no-cache scripts e2e deploy/alert-sink

step "Shell: shellcheck"
mapfile -t shells < <(git ls-files '*.sh')
docker run --rm "${U[@]}" -v "$ROOT":/mnt -w /mnt koalaman/shellcheck:v0.11.0 -S warning "${shells[@]}"
echo "    ${#shells[@]} scripts ok"

step "GitHub Actions: actionlint"
docker run --rm "${U[@]}" -v "$ROOT":/repo -w /repo rhysd/actionlint:1.7.12 -no-color

if command -v kustomize >/dev/null; then
  step "Kustomize: render every entry point"
  for d in deploy/k8s/base deploy/k8s/mesh deploy/k8s/gateway deploy/k8s/observability deploy/k8s/kafka \
           deploy/k8s/monitoring deploy/k8s/overlays/kind e2e/loadtest/k8s services/*/deploy; do
    [[ -f "$d/kustomization.yaml" ]] || continue
    kustomize build --load-restrictor LoadRestrictionsNone "$d" >/dev/null
    echo "    $d ok"
  done
fi
step "Docs: markdown relative links / anchors"
python3 scripts/check-links.py --offline

echo; echo "LINT OK"
