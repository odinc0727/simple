# syntax=docker/dockerfile:1
# 迁移镜像（Kubernetes Job 使用；compose 中用挂载代替）
#   docker build -f db/migrate.Dockerfile -t simple/migrate:dev .
# 复用数据库镜像（自带 psql 19 / pg_isready），与数据库版本严格一致。
# 文档：Dockerfile 语法 https://docs.docker.com/reference/dockerfile/
#       Kubernetes Job https://kubernetes.io/docs/concepts/workloads/controllers/job/
FROM simple/postgres:19-postgis3.7-pgvector0.8.7
COPY db/migrations /migrations
COPY scripts/migrate.sh /usr/local/bin/migrate.sh
ENTRYPOINT ["bash", "/usr/local/bin/migrate.sh"]
