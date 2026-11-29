# syntax=docker/dockerfile:1
# =============================================================================
# 平台维护进程镜像（Go 1.27，多阶段构建）
# 构建上下文 = 本目录（platform/db/maintenance）；平台库通过 BuildKit 命名上下文传入：
#   docker build -t simple/maintenance:dev --build-context platform=platform/go platform/db/maintenance
# 文档：命名上下文 https://docs.docker.com/build/building/context/#named-contexts
# =============================================================================
FROM golang:1.27.4-trixie AS build
# go.mod 的 replace 指向 ../../go：按同样的相对位置摆放（/src/platform/db/maintenance 与 /src/platform/go）
ENV GOWORK=off GOFLAGS=-buildvcs=false
WORKDIR /src/platform/db/maintenance
COPY --from=platform go.mod go.sum /src/platform/go/
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY --from=platform . /src/platform/go/
COPY . .
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -o /out/service .

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 app
COPY --from=build /out/service /usr/local/bin/service
USER app
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/service"]
