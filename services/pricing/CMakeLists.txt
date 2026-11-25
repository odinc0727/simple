# pricing 服务（C++26 + Apache bRPC）
cmake_minimum_required(VERSION 3.28)
project(pricing LANGUAGES CXX)
include(${CMAKE_CURRENT_LIST_DIR}/../../cmake/brpc_service.cmake)
add_brpc_service(pricing
    SOURCES src/main.cpp
    PROTOS  simple/pricing/v1/pricing.proto simple/promotion/v1/promotion.proto)
