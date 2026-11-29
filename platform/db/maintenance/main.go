// maintenance —— 平台数据库维护进程（Go）
//
// 职责：每 RETENTION_INTERVAL（默认 1m）调用一次 ops.run_retention()（platform/db/migrations/0027_maintenance_registry.sql），
// 按各服务在 ops.*_registry 里登记的表执行：
//   - 按月分区表补未来分区；整月早于保留期的分区 DETACH + DROP
//   - 登记了归档表的 outbox：已投递超过保留期的行搬入归档（目前是 payment-adapter；order 自己归档，见 services/order/relay.go）
//   - 各 inbox 超过保留期的去重记录删除；ops.jobs 超过 14 天的运行记录删除
//
// 为什么独立成平台进程（以前在 order 服务里跑）：保留策略横跨所有服务，放在某个业务服务里，
//
//	这个服务就得知道别人的表（拆分前 ops.run_retention 硬编码了 5 个服务的表名）。现在：
//	- 服务只在自己的迁移里调用 ops.register_*，平台过程按注册表执行，彼此不知道对方的表
//	- 本进程用专用角色 maintenance_svc，只有 EXECUTE ops.run_retention / ops.record_job 两个权限
//	- 多副本安全：过程内事务级咨询锁，其余副本立即返回 skipped
//
// 可观测性（指标名与旧实现相同，告警 RetentionJobStale / RetentionJobErrors 不用改表达式）：
//
//	ops_retention_rows_total{target}               target = outbox_archived_<source> / inbox_<consumer> / jobs
//	ops_retention_partitions_created_total         新建的分区数
//	ops_retention_partitions_dropped_total         删除的过期分区数
//	ops_retention_last_success_timestamp_seconds   最近一次成功（含 skipped）的 Unix 时间
//	ops_retention_errors_total                     过程报错或报告里带 errors 的次数
//	ops.jobs：job_name = 'ops.retention'，detail = 过程返回的 JSON 报告
//
// 端口 :8080  /healthz /readyz（postgres）/metrics /debug/pprof/*
// 环境变量：DATABASE_URL、RETENTION_INTERVAL（Go duration，默认 1m）、HTTP_ADDR、LOG_LEVEL
// 文档：CALL 与 INOUT 参数 https://www.postgresql.org/docs/current/sql-call.html
//
//	咨询锁 https://www.postgresql.org/docs/current/explicit-locking.html#ADVISORY-LOCKS
package main

import (
	"context"
	"log/slog"
	"os"
	"time"

	"simple/platform"
)

func main() {
	log := platform.NewLogger("maintenance")
	ctx := context.Background()
	shutdownTracing := platform.InitTracing(ctx, "maintenance")

	interval, err := time.ParseDuration(platform.Env("RETENTION_INTERVAL", "1m"))
	if err != nil || interval < time.Second {
		log.Error("invalid RETENTION_INTERVAL", "value", os.Getenv("RETENTION_INTERVAL"))
		os.Exit(1)
	}
	pool, err := platform.NewPool(ctx, platform.Env("DATABASE_URL",
		"postgres://maintenance_svc@postgres:5432/simple?application_name=maintenance"))
	if err != nil {
		log.Error("postgres unavailable", "err", err)
		os.Exit(1)
	}
	app := &platform.App{
		Name:     "maintenance",
		Ops:      platform.NewOpsServer(platform.ReadinessCheck{Name: "postgres", Check: pool.Ping}),
		HTTPAddr: platform.Env("HTTP_ADDR", ":8080"),
		Workers:  []func(context.Context){func(ctx context.Context) { runRetentionLoop(ctx, pool, interval) }},
		Cleanup:  []func(){pool.Close, platform.FlushTracing(shutdownTracing)},
	}
	if err := app.Run(); err != nil {
		slog.Error("exited with error", "err", err)
		os.Exit(1)
	}
}
