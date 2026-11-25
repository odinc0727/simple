# syntax=docker/dockerfile:1
# =============================================================================
# GraphQL BFF 镜像（构建上下文 = 仓库根目录，以便拷贝 proto/）
#   docker build -f services/bff/Dockerfile -t simple/bff:dev .
# Node 官方镜像：https://hub.docker.com/_/node   Node 26 为 LTS 线：https://nodejs.org/en/about/previous-releases
# 多阶段：build 阶段 tsc 编译；runtime 阶段只装生产依赖（npm ci --omit=dev）
#   https://docs.npmjs.com/cli/commands/npm-ci
# =============================================================================
ARG NODE_IMAGE=node:26.13.1-trixie-slim

FROM ${NODE_IMAGE} AS build
WORKDIR /app
COPY services/bff/package.json services/bff/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund
COPY services/bff/tsconfig.json ./
COPY services/bff/src ./src
RUN npx tsc -p tsconfig.json

FROM ${NODE_IMAGE}
# LOG_JSON=1：graphql-yoga 6 内置 Hive Logger 输出 JSON（与其他服务的结构化日志一致，便于 Loki 解析）
#   https://the-guild.dev/graphql/hive/docs/logger
ENV NODE_ENV=production \
    LOG_JSON=1 \
    PORT=4000 \
    PROTO_DIR=/app/proto
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
COPY services/bff/package.json services/bff/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --omit=dev --no-audit --no-fund
COPY --from=build /app/dist ./dist
COPY proto ./proto
USER node
EXPOSE 4000
# --import 先加载 OTel（必须早于业务模块），--enable-source-maps 让栈回溯指向 .ts 源码
# 诊断：kill -USR1 打开 inspector；`node --report-on-signal` 可输出诊断报告（含 JS 栈 / libuv 句柄）
#   https://nodejs.org/api/report.html
CMD ["node", "--enable-source-maps", "--report-on-signal", "--report-signal=SIGUSR2", "--report-directory=/tmp", \
     "--import", "./dist/telemetry.js", "dist/index.js"]
