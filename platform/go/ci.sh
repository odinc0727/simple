#!/usr/bin/env bash
# =============================================================================
# 平台 Go 库（module simple/platform）的独立 CI 入口（scripts/ci/*.sh 与 .github/workflows/platform.yml 共用；只依赖 docker）
#   用法：platform/go/ci.sh [lint|test|all]（默认 all）
#   lint：gofmt -l + go vet；test：go test -race（GOWORK=off：按独立 module 检查，不借用 go.work 里的其他模块）
#   本库被所有 Go 服务通过 replace 引用：改动会触发各 svc-<go 服务>.yml（路径过滤含 platform/go/**）。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GO_IMAGE=golang:1.27.4-trixie
go_run() { docker run --rm -e GOWORK=off -e GOFLAGS=-buildvcs=false -e CGO_ENABLED=1 -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache \
             -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache -v "$HERE":/src:ro -w /src "$GO_IMAGE" sh -euc "$1"; }
lint()  { go_run 'out=$(gofmt -l .); [ -z "$out" ] || { echo "gofmt needed: $out"; exit 1; }; go vet ./...'; echo "platform/go lint ok"; }
test_() { go_run 'go test -race -count=1 ./...'; echo "platform/go test ok"; }
case "${1:-all}" in
  lint) lint ;; test) test_ ;; all) lint; test_ ;;
  *) echo "usage: $0 [lint|test|all]" >&2; exit 2 ;;
esac
