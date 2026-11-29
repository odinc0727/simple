# promotion 服务（C++26 + Apache bRPC）
# 公共构建逻辑（protoc 生成、链接 bRPC/protobuf/gflags）见 platform/cpp/cmake/brpc_service.cmake
# 文档：CMake https://cmake.org/cmake/help/latest/  ·  Apache bRPC https://brpc.apache.org/docs/getting_started/
# 构建：cmake -S services/promotion -B _build && cmake --build _build
cmake_minimum_required(VERSION 3.28)
project(promotion LANGUAGES CXX)
# 仓库内依赖：平台 C++ 构建逻辑与 OTel 封装（platform/cpp）、契约（contracts/proto）。
# 默认按单仓相对位置查找；独立构建时可用 -DPLATFORM_CPP_DIR=... -DCONTRACTS_PROTO_DIR=... 指向别处。
set(PLATFORM_CPP_DIR "${CMAKE_CURRENT_LIST_DIR}/../../platform/cpp" CACHE PATH "platform/cpp 目录")
set(CONTRACTS_PROTO_DIR "${CMAKE_CURRENT_LIST_DIR}/../../contracts/proto" CACHE PATH "contracts/proto 目录")
include(${PLATFORM_CPP_DIR}/cmake/brpc_service.cmake)
add_brpc_service(promotion
    SOURCES src/main.cpp
    PROTOS  simple/promotion/v1/promotion.proto)
