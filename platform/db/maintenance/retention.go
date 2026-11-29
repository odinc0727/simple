package main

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
		Help: "ops.run_retention 归档或删除的行数（target：outbox_archived_<source> / inbox_<consumer> / jobs）",
	}, []string{"target"})
	retentionPartitionsCreated = promauto.NewCounter(prometheus.CounterOpts{
		Name: "ops_retention_partitions_created_total", Help: "ops.run_retention 新建的月分区数",
	})
	retentionPartitionsDropped = promauto.NewCounter(prometheus.CounterOpts{
		Name: "ops_retention_partitions_dropped_total", Help: "ops.run_retention 删除的过期分区数",
	})
	retentionLastSuccess = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "ops_retention_last_success_timestamp_seconds",
		Help: "最近一次 ops.run_retention 成功返回的 Unix 时间（另一副本持锁时的 skipped 也算成功）",
	})
	retentionErrors = promauto.NewCounter(prometheus.CounterOpts{
		Name: "ops_retention_errors_total", Help: "ops.run_retention 调用失败或报告中带 errors 的次数",
	})
)

// retentionReport 对应 ops.run_retention 的 p_report（jsonb，0027 的格式）
type retentionReport struct {
	Skipped           bool             `json:"skipped"`
	PartitionsCreated int              `json:"partitions_created"`
	OutboxArchived    map[string]int64 `json:"outbox_archived"` // source → 行数
	InboxDeleted      map[string]int64 `json:"inbox_deleted"`   // consumer → 行数
	JobsDeleted       int64            `json:"jobs_deleted"`
	PartitionsDropped []string         `json:"partitions_dropped"`
	Errors            []string         `json:"errors"`
}

// total 返回本次处理的行数（写进 ops.jobs.affected）
func (r retentionReport) total() int64 {
	n := r.JobsDeleted
	for _, v := range r.OutboxArchived {
		n += v
	}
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
	for src, n := range r.OutboxArchived {
		retentionRows.WithLabelValues("outbox_archived_" + src).Add(float64(n))
	}
	for c, n := range r.InboxDeleted {
		retentionRows.WithLabelValues("inbox_" + c).Add(float64(n))
	}
	retentionRows.WithLabelValues("jobs").Add(float64(r.JobsDeleted))
	retentionPartitionsCreated.Add(float64(r.PartitionsCreated))
	retentionPartitionsDropped.Add(float64(len(r.PartitionsDropped)))
	if len(r.Errors) > 0 {
		retentionErrors.Inc()
	}
}

// runOnce 调用一次过程并记录结果；返回报告（失败时 err 非 nil）
func runOnce(ctx context.Context, db *pgxpool.Pool) (retentionReport, error) {
	started := time.Now()
	var raw []byte
	var rep retentionReport
	err := db.QueryRow(ctx, `CALL ops.run_retention(p_report => NULL)`).Scan(&raw)
	if err == nil {
		err = json.Unmarshal(raw, &rep)
	}
	if err != nil {
		retentionErrors.Inc()
		slog.Error("retention run failed", "err", err)
		_, _ = db.Exec(ctx, `SELECT ops.record_job('ops.retention', 'failed', $1, 0, $2)`, started, err.Error())
		return rep, err
	}
	rep.observe(time.Now())
	if rep.Skipped {
		return rep, nil // 另一副本正在做，不重复记录
	}
	st := "succeeded"
	if len(rep.Errors) > 0 {
		st = "failed"
		slog.Error("retention run reported errors", "errors", rep.Errors)
	}
	_, _ = db.Exec(ctx, `SELECT ops.record_job('ops.retention', $1, $2, $3, $4)`, st, started, rep.total(), string(raw))
	return rep, nil
}

// runRetentionLoop 启动时先执行一次（新环境立刻补齐分区），之后每 interval 一次
func runRetentionLoop(ctx context.Context, db *pgxpool.Pool, interval time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		_, _ = runOnce(ctx, db)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}
