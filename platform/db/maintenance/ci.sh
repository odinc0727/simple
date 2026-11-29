#!/usr/bin/env bash
# =============================================================================
# 平台维护进程（platform/db/maintenance）的独立 CI 入口（scripts/ci/*.sh 与 .github/workflows/platform.yml 共用；只依赖 docker）
#   用法：platform/db/maintenance/ci.sh [lint|test|it|build|all]（默认 all）
#   lint ：gofmt -l + go vet；test：go test -race；
#   it   ：集成测试（platform/db/testdb.sh 临时库，用 maintenance_svc 角色调用 ops.run_retention，见 retention_test.go）
#   build：docker build simple/maintenance:dev（命名上下文 platform → platform/go）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
GO_IMAGE=golang:1.27.4-trixie                # 版本见 docs/VERSIONS.md
NAME=maintenance
go_run() {
  docker run --rm ${NET:+--network "$NET"} ${IT_ENV:-} -e GOWORK=off -e GOFLAGS=-buildvcs=false -e CGO_ENABLED=1 \
    -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache \
    -v "$HERE":/src/platform/db/$NAME:ro -v "$REPO/platform/go":/src/platform/go:ro \
    -w /src/platform/db/$NAME "$GO_IMAGE" sh -euc "$1"
}
lint()  { go_run 'out=$(gofmt -l .); [ -z "$out" ] || { echo "gofmt needed:"; echo "$out"; exit 1; }; go vet ./...'; echo "$NAME lint ok"; }
test_() { go_run 'go test -race -count=1 ./...'; echo "$NAME test ok"; }
it() {
  local db; db="$("$REPO/platform/db/testdb.sh" up "$NAME")"
  trap '"$REPO/platform/db/testdb.sh" down "$NAME"' RETURN
  NET="$db" IT_ENV="-e IT_DATABASE_URL=postgres://maintenance_svc:maintenance_svc@$db/simple -e IT_ADMIN_URL=postgres://postgres:test@$db/simple" \
    go_run 'go test -count=1 -run Integration -v ./...'
  echo "$NAME it ok"
}
build() {
  docker build -q -t simple/$NAME:dev --build-context platform="$REPO/platform/go" "$HERE" >/dev/null
  echo "$NAME image simple/$NAME:dev ok"
}
case "${1:-all}" in
  lint) lint ;; test) test_ ;; it) it ;; build) build ;; all) lint; test_; it; build ;;
  *) echo "usage: $0 [lint|test|it|build|all]" >&2; exit 2 ;;
esac
