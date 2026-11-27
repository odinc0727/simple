#!/usr/bin/env bash
# =============================================================================
# CI 静态检查（本地与 GitHub Actions 共用；只依赖 docker，工具全部以固定版本镜像运行）
#   用法：scripts/ci/lint.sh
#   Go：      gofmt + go vet                    golang:1.27.4-trixie   https://pkg.go.dev/cmd/vet
#   Python：  ruff check（配置见 ruff.toml）      ghcr.io/astral-sh/ruff:0.17.6   https://docs.astral.sh/ruff/
#   Shell：   shellcheck -S warning              koalaman/shellcheck:v0.11.0     https://www.shellcheck.net/
#   TS：      tsc --noEmit（bff、web）            node:26.13.1-trixie-slim
#   Actions： actionlint（含内嵌 run 脚本的 shellcheck）  rhysd/actionlint:1.7.12  https://github.com/rhysd/actionlint
#   K8S：     kustomize build 全部入口能渲染       （若本机有 kustomize）
#   文档：    Markdown 相对链接与锚点               scripts/check-links.py --offline（宿主机 python3，仅标准库）
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
GO_IMAGE=golang:1.27.4-trixie
NODE_IMAGE=node:26.13.1-trixie-slim
# 会写仓库目录的工具（python 等）以当前用户运行，避免留下 root 属主文件；
# Go / npm 只写命名卷（simple-ci-*，root 属主）里的缓存，按镜像默认用户运行
U=(--user "$(id -u):$(id -g)" -e HOME=/tmp)

step() { printf '\n==> %s\n' "$*"; }

step "Go: gofmt"
unformatted=$(docker run --rm "${U[@]}" -v "$ROOT":/src -w /src "$GO_IMAGE" gofmt -l internal services gen)
[[ -z "$unformatted" ]] || { echo "gofmt needed:"; echo "$unformatted"; exit 1; }

step "Go: go vet"
docker run --rm -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache -e GOFLAGS=-mod=mod \
  -v simple-ci-gomod:/tmp/gomod -v "$ROOT":/src -w /src "$GO_IMAGE" go vet ./...

step "Python: ruff check"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src ghcr.io/astral-sh/ruff:0.17.6 check --no-cache services/notification scripts tools

step "Shell: shellcheck"
docker run --rm "${U[@]}" -v "$ROOT":/mnt -w /mnt koalaman/shellcheck:v0.11.0 -S warning scripts/*.sh scripts/ci/*.sh scripts/lib/*.sh \
  deploy/compose/redis/redis-start.sh docker/patroni/*.sh

step "GitHub Actions: actionlint"
docker run --rm "${U[@]}" -v "$ROOT":/repo -w /repo rhysd/actionlint:1.7.12 -no-color

step "TypeScript: tsc --noEmit (bff, web)"
for app in bff web; do
  docker run --rm -v "$ROOT/services/$app":/app -v "simple-ci-node-$app":/app/node_modules -w /app "$NODE_IMAGE" \
    sh -c 'npm ci --no-audit --no-fund --no-update-notifier --loglevel=error >/dev/null && npx tsc -p tsconfig.json --noEmit'
  echo "    $app ok"
done

if command -v kustomize >/dev/null; then
  step "Kustomize: render every entry point"
  for d in base mesh gateway observability kafka monitoring loadtest overlays/kind; do
    kustomize build --load-restrictor LoadRestrictionsNone "deploy/k8s/$d" >/dev/null
    echo "    deploy/k8s/$d ok"
  done
fi
step "Docs: markdown relative links / anchors"
python3 scripts/check-links.py --offline

echo; echo "LINT OK"
