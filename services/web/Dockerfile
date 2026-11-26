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
# 模板 → /etc/nginx/conf.d/default.conf（入口脚本 20-envsubst-on-templates.sh 生成）
#   NGINX_ENTRYPOINT_LOCAL_RESOLVERS：让 15-local-resolvers.envsh 导出 NGINX_LOCAL_RESOLVERS
#   NGINX_ENVSUBST_FILTER：只替换这两个前缀的变量，避免误替换其它环境变量
#   https://github.com/nginxinc/docker-nginx/blob/master/README.md
COPY default.conf.template /etc/nginx/templates/default.conf.template
ENV NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1 \
    NGINX_ENVSUBST_FILTER="^(NGINX_LOCAL_RESOLVERS|BFF_UPSTREAM)$" \
    BFF_UPSTREAM=bff:4000
COPY --from=build /app/dist /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=2s CMD wget -qO- http://127.0.0.1:8080/healthz || exit 1
