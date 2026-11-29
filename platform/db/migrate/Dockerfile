# syntax=docker/dockerfile:1
# 迁移镜像 simple/migrate（K8S Job 使用；compose 中用挂载代替）。不要直接 docker build，用 build.sh：
#   platform/db/migrate/build.sh     # 先用 collect.sh 汇总 platform 与各服务的迁移目录，再以该临时目录为构建上下文
# 复用数据库镜像（自带 psql 19 / pg_isready），与数据库版本严格一致。
# 文档：Dockerfile 语法 https://docs.docker.com/reference/dockerfile/
#       Kubernetes Job https://kubernetes.io/docs/concepts/workloads/controllers/job/
FROM simple/postgres:19-postgis3.7-pgvector0.8.7
COPY migrate.sh legacy-versions.txt /usr/local/lib/migrate/
COPY migrations /migrations
ENTRYPOINT ["bash", "/usr/local/lib/migrate/migrate.sh"]
