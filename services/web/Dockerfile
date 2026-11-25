# syntax=docker/dockerfile:1
# =============================================================================
# React 前端镜像：Node 构建 → nginx 托管静态文件
#   Vite 生产构建：https://vite.dev/guide/build.html
#   nginx 官方镜像（非 root 端口 8080）：https://hub.docker.com/_/nginx
# =============================================================================
FROM node:26.13.1-trixie-slim AS build
WORKDIR /app
ENV PUPPETEER_SKIP_DOWNLOAD=1
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund
COPY tsconfig.json vite.config.ts index.html ./
COPY src ./src
RUN npm run build

FROM nginx:1.31.10-alpine
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /app/dist /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=2s CMD wget -qO- http://127.0.0.1:8080/healthz || exit 1
