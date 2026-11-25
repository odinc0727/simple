# =============================================================================
# 所有 C++ bRPC 服务共用的多阶段 Dockerfile
# =============================================================================
# 构建（在仓库根目录作为 context）：
#   docker build -f services/brpc.Dockerfile --build-arg SERVICE=pricing -t simple/pricing .
# 阶段：
#   build   ：基于 simple/brpc-base（GCC 15.3 + bRPC 1.18.0），生成 protobuf 代码并编译
#   runtime ：debian:trixie-slim + 运行时动态库 + gdb/elfutils（线程转储用）
# 多阶段构建文档：https://docs.docker.com/build/building/multi-stage/
# =============================================================================
# brpc-otel-base = brpc-base + opentelemetry-cpp 1.30（docker/brpc-otel-base/Dockerfile）
ARG BRPC_BASE=simple/brpc-otel-base:1.18.0-otel1.30.0
FROM ${BRPC_BASE} AS build
ARG SERVICE
# libpq：recommendation 通过 libpq 访问 PostgreSQL（https://www.postgresql.org/docs/current/libpq.html）
RUN apt-get update && apt-get install -y --no-install-recommends libpq-dev && rm -rf /var/lib/apt/lists/*
COPY cmake /src/cmake
COPY libs/cpp /src/libs/cpp
COPY proto /src/proto
COPY services/${SERVICE} /src/services/${SERVICE}
RUN cmake -S /src/services/${SERVICE} -B /src/_build -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    && cmake --build /src/_build -j4 \
    && cp /src/_build/${SERVICE} /usr/local/bin/service

FROM debian:trixie-slim AS runtime
# libgflags/libprotobuf/libleveldb/libssl：bRPC 运行时依赖；
# libcurl：OpenTelemetry OTLP/HTTP 导出；gdb + elfutils(eu-stack)：线程转储（scripts/threaddump.sh）；curl：健康检查
RUN apt-get update && apt-get install -y --no-install-recommends \
        libgflags2.2 libprotobuf32t64 libleveldb1d libsnappy1v5 libssl3t64 zlib1g libpq5 libcurl4t64 \
        gdb elfutils curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/bin/service /usr/local/bin/service
# 非 root 运行
RUN useradd --system --uid 10001 app
USER app
ENTRYPOINT ["/usr/local/bin/service"]
