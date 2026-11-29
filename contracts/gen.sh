#!/usr/bin/env bash
# =============================================================================
# 从 contracts/proto 生成 Go 代码到 contracts/gen/go（独立 module simple/contracts）
#   用法：contracts/gen.sh            # 生成
#         contracts/gen.sh --check    # 生成到临时目录并与已提交的代码比较（CI 用：契约改了却忘了重新生成会失败）
# 只依赖 docker：buf 二进制取自官方镜像 bufbuild/buf，插件在 golang 镜像里按固定版本 go install。
#   buf generate：https://buf.build/docs/generate/overview/
#   版本见 docs/VERSIONS.md
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BUF_IMAGE="bufbuild/buf:1.75.0"
GO_IMAGE="golang:1.27.4-trixie"
PROTOC_GEN_GO="v1.36.12"
PROTOC_GEN_GO_GRPC="v1.6.2"
check=false
[[ "${1:-}" == "--check" ]] && check=true

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
chmod 755 "$work"
# 把 buf 静态二进制拷出来，挂进 golang 容器（buf 镜像是 alpine，没有 Go 工具链）
docker run --rm --entrypoint cat "$BUF_IMAGE" /usr/local/bin/buf > "$work/buf"
chmod +x "$work/buf"
mkdir -p "$work/out"
cp -r "$HERE/proto" "$HERE/buf.yaml" "$HERE/buf.gen.yaml" "$work/out/"
docker run --rm -e GOMODCACHE=/tmp/gomod -e GOCACHE=/tmp/gocache -v simple-ci-gomod:/tmp/gomod \
  -v "$work":/w -w /w/out "$GO_IMAGE" bash -euo pipefail -c "
    GOBIN=/w/bin go install google.golang.org/protobuf/cmd/protoc-gen-go@${PROTOC_GEN_GO}
    GOBIN=/w/bin go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@${PROTOC_GEN_GO_GRPC}
    PATH=/w/bin:\$PATH /w/buf generate
    chown -R $(id -u):$(id -g) /w"
if $check; then
  # 只比较生成的 .go 文件（go.mod / go.sum / doc.go 是手写的）
  diff -ru <(cd "$HERE/gen/go" && find . -name '*.pb.go' | sort | xargs cat) \
           <(cd "$work/out/gen/go" && find . -name '*.pb.go' | sort | xargs cat) >/dev/null \
    || { echo "contracts/gen/go 与 proto 不一致：请运行 contracts/gen.sh 并提交" >&2; exit 1; }
  echo "generated code up to date"
else
  find "$HERE/gen/go" -name '*.pb.go' -delete 2>/dev/null || true
  mkdir -p "$HERE/gen/go"
  (cd "$work/out/gen/go" && find . -name '*.pb.go' -exec cp --parents {} "$HERE/gen/go/" \;)
  echo "generated: $(find "$HERE/gen/go" -name '*.pb.go' | wc -l) Go files"
fi
