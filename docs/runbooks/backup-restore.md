# PostgreSQL 备份与恢复

逻辑备份（`pg_dump --format=custom`），覆盖整个 `simple` 库（所有 schema、扩展、RLS 策略、数据）。
官方文档：[pg_dump](https://www.postgresql.org/docs/current/app-pgdump.html) ·
[pg_restore](https://www.postgresql.org/docs/current/app-pgrestore.html) ·
[备份与恢复](https://www.postgresql.org/docs/current/backup.html)

| | compose | K8S（kind） |
| --- | --- | --- |
| 备份 | `scripts/pg-backup.sh backup` → `backups/`（已 gitignore） | CronJob `postgres-backup`，每日 03:17 UTC → PVC `postgres-backups`（8Gi），保留 7 份且不超过 `BUDGET_MB`（见下文“容量与保留”） |
| 手动补备 | 同上 | `kubectl -n simple create job --from=cronjob/postgres-backup backup-now` |
| 恢复演练 | `scripts/pg-backup.sh restore-check` | `kubectl apply -f deploy/k8s/ops/postgres-restore-check.yaml` |
| 告警 | — | `PostgresBackupTooOld`（>26h 无成功）、`KubeJobFailed` |

**局限**：备份和数据库在同一台机器 / 同一存储，只防误删误改，不防磁盘或节点损坏；逻辑备份只能恢复到备份时刻。
生产建议用 [CloudNativePG](https://cloudnative-pg.io/docs/1.30/backup/) 或
[pgBackRest](https://pgbackrest.org/user-guide.html)：WAL 归档 + 基础备份到异地对象存储，支持时间点恢复（PITR）。

## 恢复演练（不影响线上库）

把最新备份恢复到临时库 `simple_restore_check`，对比关键表行数后删除临时库。

```console
$ scripts/pg-backup.sh backup && scripts/pg-backup.sh restore-check      # compose，2026-11-26 01:24 UTC
backup ok: …/backups/simple-20261126T012422Z.dump (4.2M)
restore from …/backups/simple-20261126T012422Z.dump
orders|outbox|products|migrations  restored: 9747|9752|5|15   live: 9747|9752|5|15
RESTORE CHECK OK

$ kubectl -n simple create job --from=cronjob/postgres-backup backup-now   # K8S，2026-11-26 01:22 UTC
$ kubectl -n simple logs job/backup-now -c pg-dump
backup ok: /backups/simple-20261126T012259Z.dump 1.3M
$ kubectl apply -f deploy/k8s/ops/postgres-restore-check.yaml
$ kubectl -n simple logs job/postgres-restore-check -c restore
restore from /backups/simple-20261126T012259Z.dump
restored : 2535|2541|5|15
live now : 2535|2541|5|15
```

列含义：`order_svc.orders` 行数 | `order_svc.outbox` 行数 | `catalog.products` 行数 | 已执行迁移数。

## 容量与保留（K8S）

实测（2026-11-27 05:33–05:35 UTC，kind，medium 数据集：60 万订单 / 20.5 万客户 / 2 万商品，加压测写入）：

```console
$ kubectl -n simple create job --from=cronjob/postgres-backup backup-now
$ kubectl -n simple logs job/backup-now -c pg-dump
removed 'simple-20261127T052322Z.dump.partial'          ← 上一次失败留下的半成品，被自动清理
backup ok: /backups/simple-20261127T053339Z.dump 628M in 13s
kept 1 backups, 627 MiB of 7600 MiB budget
# 第二次：backup ok: …053409Z.dump 627M in 12s / kept 2 backups, 1253 MiB of 7600 MiB budget
```

- **PVC 大小**：(KEEP 7 份 + 1 份正在写的 `.partial`) × 628 MiB × 1.3 余量 ≈ 6.5 GiB → 申请 **8Gi**，`BUDGET_MB=7600`（留约 7% 给文件系统）。
  旧值 2Gi 只够放 3 份 medium 备份。
- **空间预算**：dump 之前先按“现有备份 + 上一份 × 1.2”估算，超过 `BUDGET_MB` 就从最旧的开始删（至少留 1 份）；dump 成功后再按 `KEEP` 删。
  数据量增长到 7 份放不下时，会自动少留几份，而不是写满卷让备份失败；超预算时日志打印 `WARNING`。
  实测（同一天，把 `BUDGET_MB` 临时改成 1500 跑一次）：`removed 'simple-20261127T053339Z.dump'` → `backup ok … 627M in 13s` →
  `kept 2 backups, 1253 MiB of 1500 MiB budget`。
- **为什么脚本自己算**：kind 的 local-path 卷就是节点上的一个目录，不限制 PVC 申请量
  （[local-path-provisioner：Cons](https://github.com/rancher/local-path-provisioner#cons)），超了也不会报错；
  真实集群的块存储写满时 `pg_dump` 会失败，`KubeJobFailed` / `PostgresBackupTooOld` 告警。
- 数据量变化后重新估算：看 `kubectl -n simple logs job/<最近一次> -c pg-dump` 里的单份大小，按上面的公式调整 PVC 和 `BUDGET_MB`。
- **未查明**：PVC 刚创建后的第一次手动备份（05:23 UTC）pg-dump 容器连续失败、达到 backoffLimit，Job 删掉 Pod 后日志丢失，原因没有拿到；
  随后 3 次（含预算测试）都一次成功。

恢复演练（同一份 627M 备份，05:36 UTC）：Job 65s 完成，
`restored : 635686|37350|20005|26` / `live now : 635686|37344|20005|26`。outbox 比线上多 6 行是正常的：
备份之后 order 服务每分钟把已发布的 outbox 搬到归档表（当时是 `ops.outbox_archive`，0027 起为 `order_svc.outbox_archive`），所以 compose 的
`restore-check` 只比较 migrations、products 和 orders，不比较 outbox。

## 灾难恢复（覆盖正式库）

> 以下步骤会丢弃备份时刻之后的全部写入，执行前确认确实需要回滚；本仓库只演练过上面的“恢复到临时库”，没有在正式库上执行过。

1. 停写：缩容所有连库的服务，避免恢复过程中有新连接。
   - K8S：`kubectl -n simple scale deploy order inventory payment-adapter notification analytics promotion pricing risk recommendation bff --replicas=0`
   - compose：`docker compose -f deploy/compose/compose.yaml stop order inventory payment-adapter notification analytics promotion pricing risk recommendation bff`
2. 先用“恢复演练”确认要用的备份能完整恢复。
3. 改名保留现库（便于回退），新建空库并恢复（K8S 在 CNPG 当前主库 Pod 中执行：`kubectl -n simple get cluster postgres -o jsonpath={.status.currentPrimary}`，备份文件先 `kubectl cp` 进去；compose 在 Patroni 主库中执行：`ROOT=. source scripts/lib/compose-ha.sh; pg_leader`。恢复写入主库后由流复制同步到副本）：
   ```sh
   psql -U postgres -c "ALTER DATABASE simple RENAME TO simple_before_restore"
   createdb -U postgres simple
   pg_restore -U postgres --dbname=simple --exit-on-error /tmp/simple-XXXX.dump
   ```
   未加 `--no-owner`：对象属主恢复为原来的迁移角色；登录角色与密码是集群级对象，不在 `pg_dump` 中，保持不变。
4. 再跑一次迁移 Job（幂等，补上备份之后新增的迁移）：`kubectl -n simple delete job migrate --ignore-not-found && kustomize build --load-restrictor LoadRestrictionsNone deploy/k8s/overlays/kind | kubectl apply -f -`（compose：`docker compose -f deploy/compose/compose.yaml up migrate`）。
5. 扩容服务，执行 `e2e/smoke.sh`（compose）或 `GRAPHQL_URL=http://localhost:18080/graphql e2e/smoke-graphql.sh`（K8S）验证；确认无误后 `DROP DATABASE simple_before_restore`。
6. Outbox 中备份时刻之后已投递的事件会在下游重复出现的可能：消费方按事件 ID 幂等去重（见 [outbox-dlq.md](outbox-dlq.md)）。
