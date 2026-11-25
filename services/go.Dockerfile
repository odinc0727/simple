# =============================================================================
# 所有 Go 服务共用的多阶段 Dockerfile（构建上下文：仓库根目录）
#   docker build -f services/go.Dockerfile --build-arg SERVICE=order -t simple/order .
# 文档：
#   官方 Go 镜像：https://hub.docker.com/_/golang
#   BuildKit 缓存挂载：https://docs.docker.com/build/cache/optimize/#use-cache-mounts
# =============================================================================
FROM golang:1.27.4-trixie AS build
ARG SERVICE
WORKDIR /src
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY gen ./gen
COPY internal ./internal
COPY services/${SERVICE} ./services/${SERVICE}
# CGO 关闭得到静态二进制；保留符号与 DWARF（不加 -s -w），pprof / delve 可读出完整栈信息
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -o /out/service ./services/${SERVICE}

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 app
COPY --from=build /out/service /usr/local/bin/service
USER app
EXPOSE 8080 9090
ENTRYPOINT ["/usr/local/bin/service"]
