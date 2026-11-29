package main

// =============================================================================
// 保留策略任务（retention）：每 interval 调用一次 ops.run_retention()（platform/db/migrations/0026.3_retention.sql）
// =============================================================================
// 一次调用做完（每类最多 batch 行，积压靠周期调用逐步追平）：
//   - 按月分区表补分区（order_status_history、outbox_archive、payment_outbox_archive：当月 + 未来 3 个月）
//   - payment_svc.outbox 已投递超过 1 天的行 → ops.payment_outbox_archive
//   - 四张 inbox 超过 14 天的行删除（去重窗口 = 2 × Kafka 主题保留期 7 天）
//   - ops.jobs 超过 14 天的运行记录删除
//   - 归档分区整月早于 3 个月前的 DETACH + DROP
// 为什么放在 order 服务：它已经在跑同类的 outbox 归档任务；过程是 SECURITY DEFINER，order_svc 只有执行这一个过程的
//   权限，碰不到其他服务的表。多副本同时调用时，过程内的事务级咨询锁让其余副本立即返回 skipped。
// 可观测性：
//   ops_retention_rows_total{target}               各类被归档 / 删除的行数（counter）
//   ops_retention_partitions_dropped_total         删除的归档分区数
//   ops_retention_last_success_timestamp_seconds   最近一次成功（含 skipped）的 Unix 时间；告警 RetentionJobStale 用它
//   ops_retention_errors_total                     过程报错或报告里带 errors（例如补分区失败）的次数
//   ops.jobs 里的 job_name = 'ops.retention'，detail 是过程返回的 JSON 报告
// 文档：Prometheus 指标类型 https://prometheus.io/docs/concepts/metric_types/
//       pgx 调用过程（CALL … INOUT 参数以结果行返回）https://www.postgresql.org/docs/current/sql-call.html
// =============================================================================

import (
	"context"
	"encoding/json"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
)

var (
	retentionRows = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "ops_retention_rows_total",
		Help: "ops.run_retention 归档或删除的行数（target：payment_outbox_archived / inbox_<schema> / jobs）",
	}, []string{"target"})
	retentionPartitionsDropped = promauto.NewCounter(prometheus.CounterOpts{
		Name: "ops_retention_partitions_dropped_total", Help: "ops.run_retention 删除的过期归档分区数",
	})
	retentionLastSuccess = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "ops_retention_last_success_timestamp_seconds",
		Help: "最近一次 ops.run_retention 成功返回的 Unix 时间（另一副本持锁时的 skipped 也算成功）",
	})
	retentionErrors = promauto.NewCounter(prometheus.CounterOpts{
		Name: "ops_retention_errors_total", Help: "ops.run_retention 调用失败或报告中带 errors 的次数",
	})
)

// retentionReport 对应 ops.run_retention 的 p_report（jsonb）
type retentionReport struct {
	Skipped           bool           `json:"skipped"`
	PartitionsCreated int            `json:"partitions_created"`
	PaymentArchived   int            `json:"payment_outbox_archived"`
	InboxDeleted      map[string]int `json:"inbox_deleted"`
	JobsDeleted       int            `json:"jobs_deleted"`
	PartitionsDropped []string       `json:"partitions_dropped"`
	Errors            []string       `json:"errors"`
}

// total 返回本次处理的行数（写进 ops.jobs.affected）
func (r retentionReport) total() int {
	n := r.PaymentArchived + r.JobsDeleted
	for _, v := range r.InboxDeleted {
		n += v
	}
	return n
}

// observe 把一次报告记到 Prometheus 指标上
func (r retentionReport) observe(now time.Time) {
	retentionLastSuccess.Set(float64(now.Unix()))
	if r.Skipped {
		return
	}
	retentionRows.WithLabelValues("payment_outbox_archived").Add(float64(r.PaymentArchived))
	retentionRows.WithLabelValues("jobs").Add(float64(r.JobsDeleted))
	for schema, n := range r.InboxDeleted {
		retentionRows.WithLabelValues("inbox_" + schema).Add(float64(n))
	}
	retentionPartitionsDropped.Add(float64(len(r.PartitionsDropped)))
	if len(r.Errors) > 0 {
		retentionErrors.Inc()
	}
}

func runRetentionJob(ctx context.Context, db *pgxpool.Pool, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		started := time.Now()
		var raw []byte
		err := db.QueryRow(ctx, `CALL ops.run_retention(p_report => NULL)`).Scan(&raw)
		var rep retentionReport
		if err == nil {
			err = json.Unmarshal(raw, &rep)
		}
		if err != nil {
			retentionErrors.Inc()
			slog.Error("retention job failed", "err", err)
			_, _ = db.Exec(ctx, `SELECT ops.record_job('ops.retention', 'failed', $1, 0, $2)`, started, err.Error())
			continue
		}
		rep.observe(time.Now())
		if rep.Skipped {
			continue // 另一副本正在做，不重复记录
		}
		st := "succeeded"
		if len(rep.Errors) > 0 {
			st = "failed"
			slog.Error("retention job reported errors", "errors", rep.Errors)
		}
		_, _ = db.Exec(ctx, `SELECT ops.record_job('ops.retention', $1, $2, $3, $4)`, st, started, rep.total(), string(raw))
	}
}
