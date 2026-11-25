# risk 服务（C++26 + Apache bRPC）
cmake_minimum_required(VERSION 3.28)
project(risk LANGUAGES CXX)
include(${CMAKE_CURRENT_LIST_DIR}/../../cmake/brpc_service.cmake)
add_brpc_service(risk
    SOURCES src/main.cpp
    PROTOS  simple/risk/v1/risk.proto)
