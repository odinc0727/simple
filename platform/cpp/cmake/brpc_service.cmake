# =============================================================================
# brpc_service.cmake —— C++ bRPC 服务公共构建逻辑
# =============================================================================
# 提供函数 add_brpc_service(<target> SOURCES ... PROTOS ... [LIBS ...])：
#   1. 用 protoc 把 PROTOS（相对 ${CONTRACTS_PROTO_DIR}，即 contracts/proto）生成 C++ 代码
#   2. 编译可执行文件，使用 C++26（-std=c++26）
#   3. 静态链接 bRPC 及其依赖；LIBS 为额外依赖（例如 recommendation 的 libpq：PostgreSQL::PostgreSQL）
#   4. 链接共用的链路追踪封装 platform/cpp/simple_otel（opentelemetry-cpp 1.30，OTLP/HTTP 导出）
#
# 调用方（services/<name>/CMakeLists.txt）在 include 之前设置两个缓存变量（默认值指向单仓内的相对位置，
# 镜像构建时由 BuildKit 命名上下文摆到同样的位置，见各服务 Dockerfile）：
#   PLATFORM_CPP_DIR     platform/cpp（本文件、simple_otel）
#   CONTRACTS_PROTO_DIR  contracts/proto（.proto 契约）
#
# 参考：
#   CMake FindProtobuf / protobuf_generate：https://cmake.org/cmake/help/latest/module/FindProtobuf.html
#   bRPC 依赖说明：https://github.com/apache/brpc/blob/master/docs/cn/getting_started.md
#   CXX_STANDARD 26：https://cmake.org/cmake/help/latest/prop_tgt/CXX_STANDARD.html
# =============================================================================
find_package(Protobuf REQUIRED)
find_package(OpenSSL REQUIRED)
find_package(Threads REQUIRED)
find_package(ZLIB REQUIRED)
find_library(BRPC_LIB    NAMES libbrpc.a brpc REQUIRED)
find_library(GFLAGS_LIB  NAMES gflags REQUIRED)
find_library(LEVELDB_LIB NAMES leveldb REQUIRED)
find_path(BRPC_INCLUDE_DIR NAMES brpc/server.h REQUIRED)
# opentelemetry-cpp 由 platform/cpp/images/brpc-otel-base 安装（CMake 包名 opentelemetry-cpp）
#   https://github.com/open-telemetry/opentelemetry-cpp/blob/main/INSTALL.md#incorporating-into-an-existing-cmake-project
find_package(opentelemetry-cpp CONFIG REQUIRED)
set(SIMPLE_OTEL_DIR "${CMAKE_CURRENT_LIST_DIR}/../simple_otel" CACHE PATH "simple_otel 目录")
if(NOT DEFINED CONTRACTS_PROTO_DIR)
    message(FATAL_ERROR "CONTRACTS_PROTO_DIR 未设置：请在服务 CMakeLists.txt 中 include 之前设置（指向 contracts/proto）")
endif()

function(add_brpc_service target)
    cmake_parse_arguments(ARG "" "" "SOURCES;PROTOS;LIBS" ${ARGN})
    set(gen_dir "${CMAKE_CURRENT_BINARY_DIR}/gen")
    file(MAKE_DIRECTORY "${gen_dir}")
    set(gen_srcs)
    foreach(p IN LISTS ARG_PROTOS)
        string(REGEX REPLACE "\\.proto$" "" base "${p}")
        set(cc "${gen_dir}/${base}.pb.cc")
        set(h  "${gen_dir}/${base}.pb.h")
        add_custom_command(
            OUTPUT "${cc}" "${h}"
            COMMAND protobuf::protoc --proto_path=${CONTRACTS_PROTO_DIR} --cpp_out=${gen_dir} ${CONTRACTS_PROTO_DIR}/${p}
            DEPENDS "${CONTRACTS_PROTO_DIR}/${p}"
            COMMENT "protoc ${p}")
        list(APPEND gen_srcs "${cc}")
    endforeach()

    add_executable(${target} ${ARG_SOURCES} ${gen_srcs} "${SIMPLE_OTEL_DIR}/simple_otel.cpp")
    set_target_properties(${target} PROPERTIES CXX_STANDARD 26 CXX_STANDARD_REQUIRED ON CXX_EXTENSIONS OFF)
    target_include_directories(${target} PRIVATE "${gen_dir}" "${BRPC_INCLUDE_DIR}" "${SIMPLE_OTEL_DIR}")
    # -fno-omit-frame-pointer：保证 gdb / eu-stack / perf 线程转储与火焰图栈完整
    target_compile_options(${target} PRIVATE -Wall -Wextra -Wno-unused-parameter -fno-omit-frame-pointer)
    # bRPC 静态库需要 --whole-archive 之外的依赖顺序：brpc → gflags/protobuf/leveldb → ssl/crypto → z/dl/rt
    # GCC 15/16 的 libstdc++ 比运行镜像 debian:trixie-slim 自带的新（GLIBCXX_3.4.35+），
    # 因此静态链接 libstdc++/libgcc，运行镜像无需安装新版 GCC 运行库。
    # https://gcc.gnu.org/onlinedocs/gcc/Link-Options.html
    target_link_options(${target} PRIVATE -static-libstdc++ -static-libgcc)
    target_link_libraries(${target} PRIVATE
        ${BRPC_LIB} ${GFLAGS_LIB} protobuf::libprotobuf ${LEVELDB_LIB}
        opentelemetry-cpp::trace opentelemetry-cpp::otlp_http_exporter
        OpenSSL::SSL OpenSSL::Crypto ZLIB::ZLIB Threads::Threads dl rt ${ARG_LIBS})
endfunction()
