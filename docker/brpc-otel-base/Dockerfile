# syntax=docker/dockerfile:1
# =============================================================================
# brpc-otel-base：在 brpc-base（GCC 15.3 + bRPC 1.18.0）之上编译安装 OpenTelemetry C++ SDK
# =============================================================================
# 版本来源（2026-11-26 核实）：
#   - opentelemetry-cpp v1.30.0（2026-10-22 发布，最新）：https://github.com/open-telemetry/opentelemetry-cpp/releases/tag/v1.30.0
#   - opentelemetry-proto：随 opentelemetry-cpp 源码中锁定的版本一同获取（third_party_release）
# 构建选项：
#   - 只启用 OTLP/HTTP（protobuf 编码）导出器：WITH_OTLP_HTTP=ON、WITH_OTLP_GRPC=OFF ——
#     避免再引入 gRPC C++（与 bRPC 的 protobuf 版本、体积冲突）；Collector 的 4318 端口接收。
#   - 静态库 + -fPIC，服务端静态链接，运行镜像只需要 libcurl。
#   - 使用发行版 protobuf 3.21（与 bRPC 共用同一份，避免 ODR 冲突）。
#   - API 使用默认的 nostd（ABI 稳定），服务以 C++26 编译、SDK 以 C++17 编译可安全混用。
# 文档：
#   安装说明：https://github.com/open-telemetry/opentelemetry-cpp/blob/main/INSTALL.md
#   OTLP/HTTP 导出器：https://github.com/open-telemetry/opentelemetry-cpp/tree/main/exporters/otlp
# =============================================================================
ARG BRPC_BASE=simple/brpc-base:1.18.0
FROM ${BRPC_BASE}
ARG OTEL_CPP_VERSION=v1.30.0
ARG JOBS=6
# libcurl（OTLP/HTTP 传输）、nlohmann-json（OTLP/HTTP 导出器编译期依赖）
RUN apt-get update && apt-get install -y --no-install-recommends libcurl4-openssl-dev nlohmann-json3-dev \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch ${OTEL_CPP_VERSION} --recurse-submodules --shallow-submodules \
        https://github.com/open-telemetry/opentelemetry-cpp.git /src/otel \
    && cmake -S /src/otel -B /src/otel/_b \
         -DCMAKE_BUILD_TYPE=RelWithDebInfo \
         -DCMAKE_CXX_STANDARD=17 \
         -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
         -DBUILD_SHARED_LIBS=OFF \
         -DBUILD_TESTING=OFF -DWITH_BENCHMARK=OFF -DWITH_EXAMPLES=OFF -DWITH_FUNC_TESTS=OFF \
         -DWITH_OTLP_HTTP=ON -DWITH_OTLP_GRPC=OFF -DWITH_OTLP_FILE=OFF \
         -DOPENTELEMETRY_INSTALL=ON \
    && cmake --build /src/otel/_b -j${JOBS} \
    && cmake --install /src/otel/_b \
    && rm -rf /src/otel
