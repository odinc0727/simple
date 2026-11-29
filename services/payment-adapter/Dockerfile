# =============================================================================
# payment-adapter（C23）多阶段构建（build → test → runtime）；构建上下文：services/payment-adapter（无仓库内依赖）
#   编译器：gcc:15.3.0-trixie（与 bRPC 服务保持一致，见 docs/VERSIONS.md）
#   依赖库：Debian trixie 的 libmicrohttpd 1.0.1 / libpq / librabbitmq 0.15 / jansson 2.14 / OpenSSL 3 / libcurl 8.14（OTLP/HTTP 导出）
# =============================================================================
FROM gcc:15.3.0-trixie AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
        libmicrohttpd-dev libpq-dev librabbitmq-dev libjansson-dev libssl-dev libcurl4-openssl-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Makefile .
COPY src ./src
RUN make

# 组件测试（docker build --target test；services/payment-adapter/ci.sh test）：启动二进制做黑盒测试，不依赖数据库 / MQ
FROM build AS test
COPY tests ./tests
RUN bash tests/component_test.sh /src/payment-adapter

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
        libmicrohttpd12t64 libpq5 librabbitmq4 libjansson4 libssl3t64 libcurl4t64 curl elfutils gdb ca-certificates \
    && rm -rf /var/lib/apt/lists/* && useradd --system --uid 10001 app
COPY --from=build /src/payment-adapter /usr/local/bin/payment-adapter
USER app
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/payment-adapter"]
