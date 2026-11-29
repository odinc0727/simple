#!/usr/bin/env bash
# =============================================================================
# 在容器中从 proto/ 生成 Go 代码到 contracts/gen/go/（不依赖宿主机安装 protoc / Go）
#
# 用法：scripts/gen-proto.sh
# 依赖：docker（https://docs.docker.com/engine/）
#
# 使用的生成器：
#   - protoc-gen-go       https://protobuf.dev/reference/go/go-generated/
#   - protoc-gen-go-grpc  https://grpc.io/docs/languages/go/quickstart/
# C++ 代码不在这里生成：各 bRPC 服务在镜像构建时用 brpc-base 中的 protoc 生成，
# 保证 protoc 与链接的 libprotobuf 版本完全一致。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GO_IMAGE="golang:1.27.4-trixie"          # 见 docs/VERSIONS.md
PROTOC_GEN_GO="v1.36.12"
PROTOC_GEN_GO_GRPC="v1.6.2"

docker run --rm -v "$ROOT":/src -w /src "$GO_IMAGE" bash -euo pipefail -c "
  apt-get update -qq && apt-get install -y -qq protobuf-compiler >/dev/null
  go install google.golang.org/protobuf/cmd/protoc-gen-go@${PROTOC_GEN_GO}
  go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@${PROTOC_GEN_GO_GRPC}
  rm -rf contracts/gen/go && mkdir -p contracts/gen/go
  protoc -I proto \
    --go_out=. --go_opt=module=simple \
    --go-grpc_out=. --go-grpc_opt=module=simple \
    \$(find proto -name '*.proto' | sort)
  chown -R $(id -u):$(id -g) gen
"
echo "generated: $(find "$ROOT/gen/go" -name '*.go' | wc -l) Go files"
