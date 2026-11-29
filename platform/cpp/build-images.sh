#!/usr/bin/env bash
# =============================================================================
# 构建 C++ 服务的基础镜像（各 C++ 服务 Dockerfile FROM 它们）：
#   simple/brpc-base:1.18.0                 GCC 15.3 + Apache bRPC 1.18.0（images/brpc-base）
#   simple/brpc-otel-base:1.18.0-otel1.30.0 + opentelemetry-cpp 1.30（images/brpc-otel-base）
# 用法：platform/cpp/build-images.sh   （已构建过时 BuildKit 缓存命中，几秒完成）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
docker build -q -t simple/brpc-base:1.18.0 "$HERE/images/brpc-base" >/dev/null
docker build -q -t simple/brpc-otel-base:1.18.0-otel1.30.0 "$HERE/images/brpc-otel-base" >/dev/null
echo "C++ base images ready"
