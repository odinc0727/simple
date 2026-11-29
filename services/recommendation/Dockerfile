# syntax=docker/dockerfile:1
# =============================================================================
# recommendation 服务镜像（C++26 + Apache bRPC 1.18，多阶段构建）
# 构建上下文 = 本目录（services/recommendation）；仓库内依赖通过 BuildKit 命名上下文显式传入：
#   contracts    → contracts/proto（.proto 契约，构建时用 brpc-base 中的 protoc 生成 C++ 代码，
#                  保证 protoc 与链接的 libprotobuf 版本完全一致）
#   platform-cpp → platform/cpp（cmake/brpc_service.cmake + simple_otel 链路追踪封装）
# 命令行（仓库根目录执行；基础镜像先用 platform/cpp/images 构建，见 platform/cpp/README.md）：
#   docker build -t simple/recommendation:dev \
#     --build-context contracts=contracts/proto --build-context platform-cpp=platform/cpp services/recommendation
# 阶段：build（编译）→ test（tests/component_test.sh：启动二进制做黑盒组件测试，docker build --target test）→ runtime
# 文档：多阶段构建 https://docs.docker.com/build/building/multi-stage/
#       命名上下文 https://docs.docker.com/build/building/context/#named-contexts
# =============================================================================
# brpc-otel-base = brpc-base + opentelemetry-cpp 1.30（platform/cpp/images/brpc-otel-base/Dockerfile）
ARG BRPC_BASE=simple/brpc-otel-base:1.18.0-otel1.30.0
FROM ${BRPC_BASE} AS build
# libpq：recommendation 通过 libpq 访问 PostgreSQL（https://www.postgresql.org/docs/current/libpq.html）
RUN apt-get update && apt-get install -y --no-install-recommends libpq-dev && rm -rf /var/lib/apt/lists/*
COPY --from=contracts . /src/contracts/proto/
COPY --from=platform-cpp . /src/platform/cpp/
COPY . /src/services/recommendation/
RUN cmake -S /src/services/recommendation -B /src/_build -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    && cmake --build /src/_build -j4 \
    && cp /src/_build/recommendation /usr/local/bin/service

# 组件测试：不依赖其他服务（下游不可达时验证降级 / 错误码），失败则构建失败
FROM build AS test
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
RUN bash /src/services/recommendation/tests/component_test.sh /usr/local/bin/service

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
