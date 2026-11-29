# recommendation

相似商品：pgvector HNSW 余弦距离（`catalog.similar_products`）。

- 语言 / 依赖：C++26 / bRPC 1.18（libpq 连接池）
- 独立 CI：[`.github/workflows/svc-recommendation.yml`](../../.github/workflows/svc-recommendation.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | `simple.recommendation.v1.RecommendationService`：[recommendation.proto](../../contracts/proto/simple/recommendation/v1/recommendation.proto)，:8004 |
| 同步调用 | PostgreSQL 只读（平台 `catalog` 函数） |
| 事件 | 无 |
| 数据 | 不拥有数据；角色 `recommendation_svc` 只有 `catalog.similar_products` 的执行权限 |
| 配置 | gflags：`--port` `--pg_dsn`（或 `DATABASE_URL`） `--pg_pool_size` `--max_concurrency` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/recommendation/ci.sh lint     # 静态检查
services/recommendation/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/recommendation/ci.sh build    # 镜像 simple/recommendation:dev
services/recommendation/ci.sh          # 以上全部（= .github/workflows/svc-recommendation.yml）
docker compose -f deploy/compose/compose.yaml up -d --build recommendation   # 在整套环境里只重建本服务
```
C++ 服务需要先有基础镜像 `simple/brpc-otel-base`（`platform/cpp/build-images.sh`，首次约 20 分钟；ci.sh 会自动构建）。

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`recommendation.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
