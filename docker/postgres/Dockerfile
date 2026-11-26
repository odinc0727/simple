# =============================================================================
# simple/postgres：PostgreSQL 19 + PostGIS 3.7 + pgvector 0.8.7
# =============================================================================
# 基础镜像：postgis/postgis:19-3.7（官方 postgres:19 之上预装 PostGIS）
#   https://hub.docker.com/r/postgis/postgis
# pgvector：从官方镜像 pgvector/pgvector:0.8.7-pg19-trixie 中直接复制编译产物
#   https://hub.docker.com/r/pgvector/pgvector
#   https://github.com/pgvector/pgvector
# 为什么不用 apt 安装 postgresql-19-pgvector：
#   两个镜像都基于 postgres:19 (Debian trixie)，扩展 ABI 在同一大版本内稳定；复制产物
#   不依赖 apt.postgresql.org 在构建时可用（在 box 上实测 apt 源返回 500 导致构建失败），
#   构建更快、更可复现。
# 版本核实见 docs/VERSIONS.md
# =============================================================================
FROM pgvector/pgvector:0.8.7-pg19-trixie AS pgvector

FROM postgis/postgis:19-3.7
COPY --from=pgvector /usr/lib/postgresql/19/lib/vector.so /usr/lib/postgresql/19/lib/
COPY --from=pgvector /usr/share/postgresql/19/extension/vector* /usr/share/postgresql/19/extension/
COPY --from=pgvector /usr/include/postgresql/19/server/extension/vector /usr/include/postgresql/19/server/extension/vector

# 预加载 pg_stat_statements（SQL 统计）与 auto_explain（慢语句执行计划），便于定位慢 SQL
#   https://www.postgresql.org/docs/current/pgstatstatements.html  https://www.postgresql.org/docs/current/auto-explain.html
CMD ["postgres", "-c", "shared_preload_libraries=pg_stat_statements,auto_explain"]
