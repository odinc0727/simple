# syntax=docker/dockerfile:1
# =============================================================================
# analytics 服务镜像（Go 1.27，多阶段构建）
# 构建上下文 = 本目录（services/analytics）；仓库内依赖通过 BuildKit 命名上下文显式传入，不再以仓库根目录为上下文：
#   contracts → contracts/gen/go（契约生成代码，Go module simple/contracts）
#   platform  → platform/go     （Go 平台库，module simple/platform）
# 命令行（仓库根目录执行）：
#   docker build -t simple/analytics:dev \
#     --build-context contracts=contracts/gen/go --build-context platform=platform/go services/analytics
# compose 中对应 build.additional_contexts（deploy/compose/compose.yaml）。
# 文档：命名上下文 https://docs.docker.com/build/building/context/#named-contexts
#       compose additional_contexts https://docs.docker.com/reference/compose-file/build/#additional_contexts
#       官方 Go 镜像 https://hub.docker.com/_/golang   缓存挂载 https://docs.docker.com/build/cache/optimize/#use-cache-mounts
# =============================================================================
FROM golang:1.27.4-trixie AS build
# 镜像里不用 go.work：服务 go.mod 的 replace 指向 ../../contracts/gen/go 与 ../../platform/go，
# 下面按同样的相对位置摆放三个目录即可
ENV GOWORK=off GOFLAGS=-buildvcs=false
WORKDIR /src/services/analytics
COPY --from=contracts go.mod go.sum /src/contracts/gen/go/
COPY --from=platform go.mod go.sum /src/platform/go/
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY --from=contracts . /src/contracts/gen/go/
COPY --from=platform . /src/platform/go/
COPY . .
# CGO 关闭得到静态二进制；保留符号与 DWARF（不加 -s -w），pprof / delve 可读出完整栈信息
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -o /out/service .

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 app
COPY --from=build /out/service /usr/local/bin/service
USER app
EXPOSE 8080 9090
ENTRYPOINT ["/usr/local/bin/service"]
