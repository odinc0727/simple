# syntax=docker/dockerfile:1
# =============================================================================
# brpc-base：所有 C++ bRPC 服务共用的构建基础镜像（GCC 15.3 + Apache bRPC 1.18.0）
# =============================================================================
# 作用：
#   在 GCC 官方镜像之上编译安装 Apache bRPC（百度开源 RPC 框架），
#   让 services/pricing、services/promotion 等 C++ 服务只需 `FROM brpc-base` 即可编译。
#
# 版本来源（2026-11-25 核实）：
#   - GCC：最新为 16.2（https://gcc.gnu.org/ ），但本镜像默认使用 GCC 15.3（15 系列最新）——
#     原因：在 box 上实测 GCC 16.2 编译出的 bRPC 1.18.0 在并发请求下崩溃
#     （bthread "sched_to itself!"、"Over dereferenced VRefId"），换 GCC 15.3 后同样压力下稳定。
#     镜像：https://hub.docker.com/_/gcc （tag 15.3.0-trixie）。可用 --build-arg GCC_VERSION=16.2.0-trixie 复现/验证。
#   - Apache bRPC 1.18.0：https://github.com/apache/brpc/releases/tag/1.18.0
#
# 参考文档：
#   - bRPC 入门与编译：https://brpc.apache.org/docs/getting_started/
#   - bRPC CMake 编译说明：https://github.com/apache/brpc/blob/master/docs/cn/getting_started.md
#   - GCC 对 C++26 的支持状态：https://gcc.gnu.org/projects/cxx-status.html
#
# 注意：
#   protobuf / gflags / leveldb 使用 Debian trixie 发行版软件包。bRPC 1.18 官方
#   CI 以发行版 protobuf 为基准，直接使用 protobuf 最新大版本（v36 / C++ 7.x，见
#   https://github.com/protocolbuffers/protobuf/releases）需要额外的 abseil 适配，
#   这一点作为“已知偏离最新版”的项记录在 docs/VERSIONS.md。
# =============================================================================
ARG GCC_VERSION=15.3.0-trixie
FROM gcc:${GCC_VERSION}

ARG BRPC_VERSION=1.18.0
# 编译并行度：box/笔记本内存有限，默认 4，可通过 --build-arg JOBS=8 调大
ARG JOBS=4

RUN apt-get update && apt-get install -y --no-install-recommends \
        cmake git ca-certificates \
        libgflags-dev libprotobuf-dev libprotoc-dev protobuf-compiler \
        libleveldb-dev libsnappy-dev libssl-dev \
        gdb elfutils procps \
    && rm -rf /var/lib/apt/lists/*

# 拉取指定 tag 的 bRPC 源码并编译安装到 /usr/local
# 兼容性补丁（已在本项目 box 上实测；GCC 16 必需，GCC 15 下无副作用，保留以便将来升级）：
#   bRPC 1.18.0 的 CMakeLists.txt 在 BRPC_COMMON_DEFINITIONS 中手动定义了
#   __STRICT_ANSI__，而 GCC 16 的 libstdc++ 在 gnu++ 模式下会因此同时启用
#   __int128 的两套特化，报 "redefinition of 'constexpr __int128 std::abs(__int128)'"。
#   这里在编译前删掉这一行定义，其余编译选项保持官方默认。
RUN git clone --depth 1 --branch ${BRPC_VERSION} https://github.com/apache/brpc.git /src/brpc \
    && sed -i '/^    __STRICT_ANSI__$/d' /src/brpc/CMakeLists.txt \
    && cmake -S /src/brpc -B /src/brpc/_b \
         -DCMAKE_BUILD_TYPE=RelWithDebInfo \
         -DWITH_GLOG=OFF -DBUILD_UNIT_TESTS=OFF -DDOWNLOAD_GTEST=OFF \
    && cmake --build /src/brpc/_b -j${JOBS} \
    && cmake --install /src/brpc/_b \
    && ldconfig \
    && rm -rf /src/brpc
