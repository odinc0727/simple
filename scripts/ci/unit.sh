#!/usr/bin/env bash
# =============================================================================
# 全仓单元 / 组件测试（本地与 .github/workflows/platform.yml 共用；只依赖 docker）
#   用法：scripts/ci/unit.sh
# 服务：依次调用 services/<name>/ci.sh test（每个服务在自己的目录里、只依赖自己声明的依赖运行；
#       各服务的 CI workflow 只跑自己的那一份）：
#   Go（order / inventory / analytics）go test -race；C++（pricing / promotion / risk / recommendation）与
#   C（payment-adapter）在 Dockerfile 的 test 阶段做黑盒组件测试；notification unittest；bff / web node --test。
# 不属于任何服务的部分：
#   services/*/ci.sh it  有数据库的 Go 服务的集成测试（platform/db/testdb.sh 起临时库，用该服务自己的角色连接）
#   platform/go          go test -race（GOWORK=off）
#   platform/db/maintenance  保留维护进程：单元 + 集成测试
#   platform/db          迁移执行器测试（全新库 + 旧库升级，见 platform/db/test-migrations.sh；需要 docker）
#   scripts/tests        gen-secrets.py（标准库 unittest）
#   e2e/seed             数据集生成器（类目与 catalog 迁移一致 / UUIDv7 / 可复现 / 文件内外键）
#   deploy/alert-sink    告警 webhook 接收端
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
PY=python:3.15.2-slim-trixie
U=(--user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1)
step() { printf '\n==> %s\n' "$*"; }

step "services: services/<name>/ci.sh test"
for svc in services/*/; do
  "${svc}ci.sh" test
done
step "services: integration tests (services/<name>/ci.sh it, each with its own database role)"
for svc in services/*/; do
  if grep -q '^it()' "${svc}ci.sh"; then "${svc}ci.sh" it; fi
done

step "platform/go: go test -race"
docker run --rm -e GOWORK=off -e GOFLAGS=-buildvcs=false -e CGO_ENABLED=1 -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache \
  -v simple-ci-gomod:/tmp/gomod -v simple-ci-gocache:/tmp/gocache -v "$ROOT":/repo:ro -w /repo/platform/go golang:1.27.4-trixie \
  go test -race -count=1 ./...

step "platform/db/maintenance: unit + integration (maintenance_svc against a migrated database)"
platform/db/maintenance/ci.sh test
platform/db/maintenance/ci.sh it

if [[ -x platform/db/test-migrations.sh ]]; then
  step "platform/db: migrations (fresh database + upgrade from legacy 0026)"
  platform/db/test-migrations.sh
fi

step "Python: scripts/tests"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src "$PY" python -m unittest discover -s scripts/tests -v
step "Python: e2e/seed"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src "$PY" python -m unittest discover -s e2e/seed -p 'test_*.py' -v
step "Python: deploy/alert-sink"
docker run --rm "${U[@]}" -v "$ROOT":/src -w /src "$PY" python -m unittest discover -s deploy/alert-sink -v

echo; echo "UNIT OK"
