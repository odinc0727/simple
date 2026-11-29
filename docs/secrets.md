# 密钥治理

仓库中**不提交任何明文密码 / 密钥**。本地开发（compose、kind）的密钥由脚本生成到被 `.gitignore` 忽略的文件，
K8S 中以 Secret 注入；生产环境应改用外部密钥管理（下文第 4 节）。

## 1. 本地：一个来源，两套环境共用

```bash
scripts/gen-secrets.py            # 幂等：生成 / 补齐 deploy/compose/.env 与 deploy/compose/rabbitmq/users.local.json
scripts/gen-secrets.py --rotate   # 轮换全部值
scripts/compose-up.sh --profile obs   # 自动调用 gen-secrets.py，再 docker compose up -d --build --wait
scripts/k8s-up.sh                     # 自动调用 gen-secrets.py + k8s-secrets.sh，再部署
```

| 文件 / 对象 | 内容 | 谁读取 |
|---|---|---|
| `deploy/compose/.env`（0600，gitignored） | `POSTGRES_PASSWORD`、10 个 `DB_PASSWORD_<ROLE>`（含监控只读角色 `DB_PASSWORD_POSTGRES_EXPORTER`）、`RABBITMQ_USER/PASSWORD`、`PAYMENT_HMAC_SECRET`、`GRAFANA_ADMIN_PASSWORD`、`LOADTEST_KEY` | Compose 自动读取同目录 `.env` 做 `${VAR}` 插值（[文档](https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/#env-file)）；`k8s-secrets.sh` |
| `deploy/compose/rabbitmq/users.local.json`（gitignored） | RabbitMQ 用户与权限，密码为加盐 SHA-256 哈希（[算法](https://www.rabbitmq.com/docs/passwords#computing-password-hash)） | RabbitMQ 启动时导入 `/etc/rabbitmq/definitions.d/`（与提交到仓库的拓扑定义 `definitions.json` 一起） |
| Secret `simple/simple-secrets` | `.env` 全部键 | 各应用按键 `secretKeyRef` 引用；DSN 用 `$(DB_PASSWORD)` 依赖变量拼接（[文档](https://kubernetes.io/docs/tasks/inject-data-application/define-interdependent-environment-variables/)） |
| Secret `simple/rabbitmq-users` | `20-users.json` | RabbitMQ StatefulSet |
| Secret `simple/k6-loadtest`、`gateway/apisix-secrets` | `LOADTEST_KEY` | k6 Job；APISIX（`apisix.yaml` 中以环境变量引用消费者 key） |
| Secret `observability/grafana-admin` | `GRAFANA_ADMIN_PASSWORD` | Grafana |

各命名空间只拿到自己需要的键；迁移 Job 也只逐键引用 `POSTGRES_PASSWORD` 与 `DB_PASSWORD_*`，拿不到 HMAC / RabbitMQ 密钥。

缺少 `.env` 时直接 `docker compose up` 会立即失败并提示 `run scripts/gen-secrets.py first`（`${VAR:?msg}` 语法），
不会悄悄用一个公开的默认密码启动。服务代码里的默认 DSN / AMQP URL 也已去掉密码；`PAYMENT_HMAC_SECRET`
在 payment-adapter（C）与开启模拟支付的 BFF 中是必填项，缺失即启动失败（fail fast）。

## 2. 数据库角色密码如何生效

平台迁移（`platform/db/migrations/0001.1`、`0012.1`、`0014.1`）建角色时用“密码 = 角色名”作占位（已执行的迁移不可修改）。
`platform/db/migrate/migrate.sh` 在全部迁移之后，对每个 `DB_PASSWORD_<ROLE>` 环境变量执行

```sql
ALTER ROLE :"role" PASSWORD :'pw';      -- psql 变量，按字面量安全转义，不拼接 SQL
```

因此占位密码在第一次迁移结束时就被覆盖。轮换：`gen-secrets.py --rotate` →（K8S 再跑 `k8s-secrets.sh`）→ 重跑迁移
→ 重启服务。`POSTGRES_PASSWORD` 只在数据卷**首次初始化**时生效；对已有数据卷轮换超级用户密码需要先
`ALTER ROLE postgres PASSWORD …`，或在开发环境直接 `docker compose down -v` 重建。

验证方法（compose）。注意要从**另一个容器**经网络连接：官方 postgres 镜像的 `pg_hba.conf` 对容器内本地连接
（Unix socket 与 127.0.0.1）是 `trust`，在 postgres 容器里 `psql -h 127.0.0.1` 用任何密码都能登录，验证不出东西。

```bash
source deploy/compose/.env
for pw in order_svc "$DB_PASSWORD_ORDER_SVC"; do
  docker run --rm --network simple_default -e PGPASSWORD="$pw" --entrypoint psql \
    simple/postgres:19-postgis3.7-pgvector0.8.7 -h postgres -U order_svc -d simple -tAc 'select current_user'
done
# 实测（2026-11-25）：占位密码 → FATAL: password authentication failed for user "order_svc"；生成的密码 → order_svc
docker compose -f deploy/compose/compose.yaml exec -T rabbitmq-0 rabbitmqctl authenticate_user simple simple
# 实测：user 'simple' - invalid credentials；用 $RABBITMQ_PASSWORD → Success
```

## 3. 已知取舍（仅开发）

- `.env` 是明文文件（权限 0600）。只适合单人开发机。
- K8S Secret 默认只做 base64 编码；kind 的 etcd 未开启静态加密（[Encrypting Secret Data at Rest](https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/)）。
- `kubectl create secret … --dry-run=client | kubectl apply` 会让密钥经过开发机；生产不要这样做。
- Grafana 仍开启匿名只读（Viewer），便于本地查看看板与数据源；生产应关闭匿名访问并接入 SSO。

## 4. 生产做法：External Secrets Operator / Vault

原则：密钥的**唯一真源**在外部密钥管理系统（HashiCorp Vault、AWS Secrets Manager、GCP Secret Manager、Azure Key Vault），
Git 中只有“引用”；集群内由控制器同步成 K8S Secret（或直接注入 Pod），并定期轮换。

### 4.1 External Secrets Operator（ESO）

https://external-secrets.io/latest/ ——把外部系统中的条目同步为 K8S Secret，应用清单（`secretKeyRef: simple-secrets`）无需修改。

```yaml
# 每个命名空间一个 SecretStore（或集群级 ClusterSecretStore），以 Vault Kubernetes 认证为例
#   https://external-secrets.io/latest/provider/hashicorp-vault/
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: { name: vault, namespace: simple }
spec:
  provider:
    vault:
      server: https://vault.example.internal:8200
      path: kv                      # KV v2 挂载点
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: simple-apps         # Vault 中绑定 ServiceAccount 的角色，策略只允许读 kv/data/simple/*
          serviceAccountRef: { name: external-secrets-reader }
---
# 取代 scripts/k8s-secrets.sh 创建的 simple-secrets：同名、同键
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: simple-secrets, namespace: simple }
spec:
  refreshInterval: 1h               # 外部轮换后最迟 1 小时同步；配合 Reloader 等工具滚动重启 Pod
  secretStoreRef: { kind: SecretStore, name: vault }
  target: { name: simple-secrets, creationPolicy: Owner }
  dataFrom:
    - extract: { key: simple/app }  # Vault kv/simple/app 中的全部键（DB_PASSWORD_ORDER_SVC、PAYMENT_HMAC_SECRET …）
```

### 4.2 Vault 动态数据库凭据（更进一步）

https://developer.hashicorp.com/vault/docs/secrets/databases/postgresql ——Vault 按需为每个 Pod 生成
带 TTL 的 PostgreSQL 用户（`CREATE ROLE … VALID UNTIL …` 并 `GRANT order_svc TO …`），到期自动吊销，
不再存在长期有效的服务密码。注入方式可选：

- Vault Agent Injector（Pod 注解，sidecar 渲染文件）：https://developer.hashicorp.com/vault/docs/platform/k8s/injector
- Vault Secrets Operator（同步为 K8S Secret）：https://developer.hashicorp.com/vault/docs/platform/k8s/vso

本项目的服务从 `DATABASE_URL` 读取连接串、启动时建连接池，使用动态凭据时需要在凭据续期 / 轮换后重建连接池
（或用 Vault Agent 渲染文件 + 进程内监听文件变化），这是切换前需要补的代码。

### 4.3 其他组件

| 组件 | 生产建议 |
|---|---|
| PostgreSQL | CloudNativePG 自动生成并轮换应用用户 Secret：https://cloudnative-pg.io/docs/1.30/applications/ |
| RabbitMQ | Messaging Topology Operator 的 `User` 资源引用 Secret：https://www.rabbitmq.com/kubernetes/operator/using-topology-operator#users-and-user-permissions ；或 Vault RabbitMQ secrets engine 动态用户 |
| APISIX 消费者 key | APISIX Secret 资源直接引用 Vault：https://apisix.apache.org/docs/apisix/terminology/secret/ |
| 支付 HMAC 密钥 | 与支付渠道约定的密钥放 Vault KV，双密钥并行验签实现无中断轮换 |
| 静态加密 | 开启 KMS v2 加密 etcd 中的 Secret：https://kubernetes.io/docs/tasks/administer-cluster/kms-provider/ |
