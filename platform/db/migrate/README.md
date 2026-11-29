# platform/db/migrate：按 owner 划分的迁移执行器

每个服务只管理自己 schema 的迁移，账本互相独立；平台（`platform/db/migrations`）管理扩展、登录角色、
参考数据 `catalog` 与公共设施 `ops`。执行器是一个只依赖 `psql` 的脚本 [migrate.sh](migrate.sh)。

| owner | 迁移目录 | schema / 账本 |
|---|---|---|
| platform | `platform/db/migrations` | `ops.schema_migrations`（另含 `catalog`、`report`） |
| inventory | `services/inventory/migrations` | `inventory_svc.schema_migrations` |
| order | `services/order/migrations` | `order_svc.schema_migrations` |
| notification | `services/notification/migrations` | `notification_svc.schema_migrations` |
| payment-adapter | `services/payment-adapter/migrations` | `payment_svc.schema_migrations` |
| analytics | `services/analytics/migrations` | `analytics_svc.schema_migrations` |

bff、pricing、promotion、risk、recommendation、web 没有自己的数据，所以没有迁移目录；它们用到的登录角色与
`catalog` 只读授权由平台迁移创建。每个迁移目录里的 `ledger.conf` 写明 schema。

## 版本与顺序

- **冻结基线（版本号 ≤ 0026）**：由旧的单目录 `db/migrations/0001–0026` 按 owner 拆分而来，**不再修改**。
  一个旧文件只属于一个 owner 时原样移动（`0005_order.sql`）；跨多个 owner 的旧文件拆成 `0007.1`、`0007.2`、`0007.3`，
  序号保持旧文件内语句的先后。
  - **全新库**：所有 owner 的基线文件放在一起按文件名全局排序执行，等价于旧迁移的执行顺序；完成后写入
    `public.schema_migrations` 的 26 条旧版本号，旧的迁移镜像在新库上也是空操作。
  - **旧库**（`public.schema_migrations` 已有全部 26 条）：只把基线文件登记到各 owner 的账本（`mode = baselined`），
    不重新执行；`public.schema_migrations` 原样保留。只执行了部分旧迁移的库会被拒绝（先用旧镜像跑完再升级）。
- **基线之后（≥ 0027）**：各 owner 独立编号、独立演进。先执行 platform，再按目录名执行各服务。
  平台迁移不能依赖任何服务的对象；服务迁移依赖平台对象时在文件头声明 `-- requires: platform/<版本>`，
  执行器会检查被依赖的版本已执行。
- 每个文件与账本记录在**同一事务**里执行（`psql --single-transaction`）；账本记录文件的 sha256，
  已执行的文件被修改会报错 —— 迁移只追加、不修改。

## 用法

```bash
platform/db/migrate/build.sh               # 构建镜像 simple/migrate:dev（K8S Job 用；compose 直接挂载各目录）
docker compose -f deploy/compose/compose.yaml run --rm migrate status    # 查看各账本
MIGRATE_ONLY=order ...                     # 只执行 platform 与 order 基线之后的迁移（单个服务独立开发）
platform/db/test-migrations.sh             # 测试：基线 == 旧迁移、全新库 == 旧库升级、旧镜像空操作、半旧库拒绝、边界检查
```

## 验证（platform/db/test-migrations.sh）

每个场景用独立的 PostgreSQL 容器（角色是集群级对象），用 `pg_dump --schema-only` 与角色属性比较：

1. 旧执行器跑旧的 0001–0026（取自提交 `5df55ab`）得到 L；新执行器只跑基线得到 FB：**FB == L**。
2. 旧执行器在新库上再跑一遍：全部 skip。
3. 新执行器升级旧库得到 U（只登记基线、执行 0027+），再跑一遍无操作；新执行器在空库上跑全部得到 F：**F == U**。
4. F 上跑 `platform/db/feature_check.sql`（业务函数自检）与 `platform/db/boundary-check.sql`（跨服务依赖必须为 0）。
5. 只执行了 0001–0010 的旧库：新执行器拒绝。

参考：Flyway 的 baseline 概念 https://documentation.red-gate.com/fd/baseline-184127456.html ；
pg_dump https://www.postgresql.org/docs/current/app-pgdump.html ；
psql 单事务执行 https://www.postgresql.org/docs/current/app-psql.html 。
