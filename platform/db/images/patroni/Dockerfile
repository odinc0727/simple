# syntax=docker/dockerfile:1
# =============================================================================
# compose 环境的 PostgreSQL 高可用节点：simple/postgres（PG19 + PostGIS + pgvector）+ Patroni 4.1.5
#   Patroni：每个节点一个守护进程，通过 etcd（DCS）选主、管理流复制、自动故障转移。
#   https://patroni.readthedocs.io/en/latest/
#   配置项：https://patroni.readthedocs.io/en/latest/yaml_configuration.html
#   环境变量覆盖：https://patroni.readthedocs.io/en/latest/ENVIRONMENT.html
# 为什么 compose 用 Patroni 而不是“一主两从手工流复制”：手工流复制主库挂掉后需要人工 promote，
#   演练中的“切换耗时”就变成人的反应时间；Patroni 自动选主（ttl 20s），客户端经 HAProxy（按 /primary 健康检查）
#   始终连到当前主库，与 K8S 中 CloudNativePG 的 rw Service 行为一致。
# Patroni 是 Python 程序，安装在独立 venv（Debian 的 python3 不允许全局 pip，PEP 668）。
# 构建：docker compose build pg-0（compose.yaml 中三个节点共用此镜像）
# =============================================================================
FROM simple/postgres:19-postgis3.7-pgvector0.8.7
ARG PATRONI_VERSION=4.1.5
# 只从 Debian 官方源安装 python3：box 的出口代理访问 apt.postgresql.org 返回 500，构建时临时移走 pgdg 源
#   （本镜像不需要 PGDG 的包；PostgreSQL 本体来自基础镜像），装完再放回
RUN mv /etc/apt/sources.list.d/pgdg.list /tmp/pgdg.list \
 && apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends python3 python3-venv curl >/dev/null \
 && python3 -m venv /opt/patroni \
 && /opt/patroni/bin/pip install --no-cache-dir -q "patroni[etcd3]==${PATRONI_VERSION}" "psycopg[binary]" \
 && rm -rf /var/lib/apt/lists/* && mv /tmp/pgdg.list /etc/apt/sources.list.d/pgdg.list \
 && ln -s /opt/patroni/bin/patroni /opt/patroni/bin/patronictl /usr/local/bin/
COPY patroni.yml /etc/patroni/patroni.yml
COPY post-bootstrap.sh /usr/local/bin/post-bootstrap.sh
USER postgres
EXPOSE 5432 8008
ENTRYPOINT ["patroni", "/etc/patroni/patroni.yml"]
