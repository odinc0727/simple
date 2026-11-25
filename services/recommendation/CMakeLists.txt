# recommendation 服务（C++26 + Apache bRPC + libpq）
cmake_minimum_required(VERSION 3.28)
project(recommendation LANGUAGES CXX)
include(${CMAKE_CURRENT_LIST_DIR}/../../cmake/brpc_service.cmake)
# FindPostgreSQL：https://cmake.org/cmake/help/latest/module/FindPostgreSQL.html
find_package(PostgreSQL REQUIRED)
add_brpc_service(recommendation
    SOURCES src/main.cpp
    PROTOS  simple/recommendation/v1/recommendation.proto
    LIBS    PostgreSQL::PostgreSQL)
