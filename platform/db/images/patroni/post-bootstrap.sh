#!/usr/bin/env bash
# Patroni bootstrap.post_bootstrap：新集群 initdb 之后在主库执行一次（参数 $1 为超级用户连接串）。
# 只建空库 simple；扩展、角色、表全部由迁移（platform/db/migrate/migrate.sh）负责，与单机 / K8S 一致。
#   https://patroni.readthedocs.io/en/latest/replica_bootstrap.html#bootstrap
set -euo pipefail
psql "$1" -v ON_ERROR_STOP=1 -c "CREATE DATABASE simple"
