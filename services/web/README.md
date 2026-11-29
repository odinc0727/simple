# web

前端：商品浏览、下单、订单时间线、任务状态。只与 bff 通信（`/graphql` 由 nginx 反代）。

- 语言 / 依赖：React 19 / Vite 8 / Apollo Client（nginx 托管）
- 独立 CI：[`.github/workflows/svc-web.yml`](../../.github/workflows/svc-web.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | 静态页面，:8080（compose 映射 8088） |
| 同步调用 | bff GraphQL |
| 事件 | 无 |
| 数据 | 无 |
| 配置 | `BFF_UPSTREAM`（nginx 模板 `default.conf.template`） |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/web/ci.sh lint     # 静态检查
services/web/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/web/ci.sh build    # 镜像 simple/web:dev
services/web/ci.sh          # 以上全部（= .github/workflows/svc-web.yml）
docker compose -f deploy/compose/compose.yaml up -d --build web   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`web.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
