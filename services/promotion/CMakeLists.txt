# promotion 服务（C++26 + Apache bRPC）
# 构建：cmake -S services/promotion -B _build && cmake --build _build
cmake_minimum_required(VERSION 3.28)
project(promotion LANGUAGES CXX)
include(${CMAKE_CURRENT_LIST_DIR}/../../cmake/brpc_service.cmake)
add_brpc_service(promotion
    SOURCES src/main.cpp
    PROTOS  simple/promotion/v1/promotion.proto)
