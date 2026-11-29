#!/usr/bin/env bash
# =============================================================================
# inventory 服务的独立 CI 入口（本地与 .github/workflows/svc-inventory.yml 共用；只依赖 docker）
#   用法：services/inventory/ci.sh [lint|test|it|build|all]（默认 all；可在任意目录执行）
#   lint ：gofmt -l + go vet          https://pkg.go.dev/cmd/gofmt  https://pkg.go.dev/cmd/vet
#   test ：go test -race -count=1     https://go.dev/doc/articles/race_detector
#   it   ：集成测试（platform/db/testdb.sh 起临时库并跑完全部迁移，用 inventory_svc 角色连接，见 server_test.go）
#   build：docker build 服务镜像 simple/inventory:dev（命名上下文传入 contracts/gen/go、platform/go）
# 全部在本目录内以 GOWORK=off 运行：只依赖本服务 go.mod 中声明的模块（replace 指向的契约与平台库），
#   不依赖仓库根目录的 go.work，证明服务可以单独开发与构建。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"          # 仅用于挂载 replace 指向的兄弟目录（contracts/gen/go、platform/go）
GO_IMAGE=golang:1.27.4-trixie                # 版本见 docs/VERSIONS.md
SVC=inventory
go_run() {
  # 只挂载本服务 + 它依赖的两个仓库内 module，按原相对位置摆放；NET 非空时加入该 docker 网络（集成测试）
  docker run --rm ${NET:+--network "$NET"} ${IT_ENV:-} -e GOWORK=off -e GOFLAGS=-buildvcs=false -e CGO_ENABLED=1 \
    -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache \
    -v "$HERE":/src/services/$SVC:ro -v "$REPO/contracts/gen/go":/src/contracts/gen/go:ro -v "$REPO/platform/go":/src/platform/go:ro \
    -w /src/services/$SVC "$GO_IMAGE" sh -euc "$1"
}
lint()  { go_run 'out=$(gofmt -l .); [ -z "$out" ] || { echo "gofmt needed:"; echo "$out"; exit 1; }; go vet ./...'; echo "$SVC lint ok"; }
test_() { go_run 'go test -race -count=1 ./...'; echo "$SVC test ok"; }
it() {
  local db; db="$("$REPO/platform/db/testdb.sh" up "$SVC")"
  trap '"$REPO/platform/db/testdb.sh" down "$SVC"' RETURN
  NET="$db" IT_ENV="-e IT_DATABASE_URL=postgres://inventory_svc:inventory_svc@$db/simple -e IT_ADMIN_URL=postgres://postgres:test@$db/simple" \
    go_run 'go test -count=1 -run Integration -v ./...'
  echo "$SVC it ok"
}
build() {
  docker build -q -t simple/$SVC:dev --build-context contracts="$REPO/contracts/gen/go" \
    --build-context platform="$REPO/platform/go" "$HERE" >/dev/null
  echo "$SVC image simple/$SVC:dev ok"
}
case "${1:-all}" in
  lint) lint ;; test) test_ ;; it) it ;; build) build ;; all) lint; test_; it; build ;;
  *) echo "usage: $0 [lint|test|it|build|all]" >&2; exit 2 ;;
esac
