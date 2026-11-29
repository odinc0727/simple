# recommendation 服务（C++26 + Apache bRPC + libpq）
cmake_minimum_required(VERSION 3.28)
project(recommendation LANGUAGES CXX)
# 仓库内依赖：平台 C++ 构建逻辑与 OTel 封装（platform/cpp）、契约（contracts/proto）。
# 默认按单仓相对位置查找；独立构建时可用 -DPLATFORM_CPP_DIR=... -DCONTRACTS_PROTO_DIR=... 指向别处。
set(PLATFORM_CPP_DIR "${CMAKE_CURRENT_LIST_DIR}/../../platform/cpp" CACHE PATH "platform/cpp 目录")
set(CONTRACTS_PROTO_DIR "${CMAKE_CURRENT_LIST_DIR}/../../contracts/proto" CACHE PATH "contracts/proto 目录")
include(${PLATFORM_CPP_DIR}/cmake/brpc_service.cmake)
# FindPostgreSQL：https://cmake.org/cmake/help/latest/module/FindPostgreSQL.html
find_package(PostgreSQL REQUIRED)
add_brpc_service(recommendation
    SOURCES src/main.cpp
    PROTOS  simple/recommendation/v1/recommendation.proto
    LIBS    PostgreSQL::PostgreSQL)
