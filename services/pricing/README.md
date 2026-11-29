# pricing

计价：小计、促销折扣、合计；promotion 失败时降级为无优惠（`promotion_degraded`）。无状态。

- 语言 / 依赖：C++26 / bRPC 1.18（同端口 gRPC / baidu_std / HTTP+JSON）
- 独立 CI：[`.github/workflows/svc-pricing.yml`](../../.github/workflows/svc-pricing.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | `simple.pricing.v1.PricingService`：[pricing.proto](../../contracts/proto/simple/pricing/v1/pricing.proto)，:8001 |
| 同步调用 | promotion（baidu_std，`--promotion_timeout_ms` / `--promotion_max_retry`） |
| 事件 | 无 |
| 数据 | 无（不连数据库） |
| 配置 | gflags：`--port` `--promotion_addr` `--promotion_lb` `--promotion_timeout_ms` `--promotion_max_retry` `--max_concurrency` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/pricing/ci.sh lint     # 静态检查
services/pricing/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/pricing/ci.sh build    # 镜像 simple/pricing:dev
services/pricing/ci.sh          # 以上全部（= .github/workflows/svc-pricing.yml）
docker compose -f deploy/compose/compose.yaml up -d --build pricing   # 在整套环境里只重建本服务
```
C++ 服务需要先有基础镜像 `simple/brpc-otel-base`（`platform/cpp/build-images.sh`，首次约 20 分钟；ci.sh 会自动构建）。

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`pricing.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
