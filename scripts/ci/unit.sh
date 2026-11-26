#!/usr/bin/env bash
# =============================================================================
# CI 单元测试（本地与 GitHub Actions 共用；只依赖 docker）
#   用法：scripts/ci/unit.sh
#   Go：           go test -race ./...（internal/platform、services/order）   https://go.dev/doc/articles/race_detector
#   Python：       scripts/tests（gen-secrets.py，标准库 unittest）、tools/alert-sink（告警 webhook 接收端）
#                  services/notification/tests（在 simple/notification:dev 镜像内，依赖与生产一致；镜像不存在则先构建）
#   Node / TS：    services/bff/test（node:test + 原生类型擦除）
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
U=(--user "$(id -u):$(id -g)" -e HOME=/tmp)
step() { printf '\n==> %s\n' "$*"; }

step "Go: go test -race"
# -race 需要 cgo（golang 官方镜像自带 gcc）
docker run --rm -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache -e GOFLAGS=-mod=mod -e CGO_ENABLED=1 \
  -v simple-ci-gomod:/tmp/gomod -v "$ROOT":/src -w /src golang:1.27.4-trixie go test -race -count=1 ./...

step "Python: scripts/tests"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src python:3.15.2-slim-trixie python -m unittest discover -s scripts/tests -v

step "Python: tools/alert-sink"
docker run --rm "${U[@]}" -e PYTHONDONTWRITEBYTECODE=1 -v "$ROOT":/src -w /src python:3.15.2-slim-trixie python -m unittest discover -s tools/alert-sink -v

step "Python: services/notification/tests"
docker image inspect simple/notification:dev >/dev/null 2>&1 || docker build -q -t simple/notification:dev services/notification >/dev/null
# 挂载当前源码覆盖镜像里的副本：测的是工作区代码，镜像只提供依赖
docker run --rm -v "$ROOT/services/notification/notification":/app/notification:ro -v "$ROOT/services/notification/tests":/app/tests:ro simple/notification:dev python -m unittest discover -s tests -v

step "Node: services/bff/test"
docker run --rm "${U[@]}" -v "$ROOT/services/bff":/app -w /app node:26.13.1-trixie-slim node --test test/

echo; echo "UNIT OK"
