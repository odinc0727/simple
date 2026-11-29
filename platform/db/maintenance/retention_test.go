// 维护进程的测试。
//
//	单元部分：过程返回的 JSON 报告能被解析，并正确累加到指标上。
//	集成部分：设置 IT_DATABASE_URL（maintenance_svc 登录角色）与 IT_ADMIN_URL 时运行（platform/db/maintenance/ci.sh it）：
//	用 maintenance_svc 调用 ops.run_retention，验证它只靠自己的两个授权就能处理所有服务登记的表
//	（payment outbox 归档、inbox 清理、补分区），并在 ops.jobs 留下记录。
package main

import (
	"context"
	"encoding/json"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus/testutil"
)

func TestReportObserve(t *testing.T) {
	raw := `{"skipped": false, "partitions_created": 2, "outbox_archived": {"payment_svc": 7},
	  "inbox_deleted": {"analytics_svc": 3, "order_svc": 0}, "jobs_deleted": 4,
	  "partitions_dropped": ["order_svc.outbox_archive_p202606"], "errors": ["boom"]}`
	var r retentionReport
	if err := json.Unmarshal([]byte(raw), &r); err != nil {
		t.Fatal(err)
	}
	if r.total() != 14 {
		t.Fatalf("total = %d, want 14", r.total())
	}
	errsBefore := testutil.ToFloat64(retentionErrors)
	r.observe(time.Unix(1000, 0))
	for target, want := range map[string]float64{"outbox_archived_payment_svc": 7, "inbox_analytics_svc": 3, "jobs": 4} {
		if got := testutil.ToFloat64(retentionRows.WithLabelValues(target)); got != want {
			t.Errorf("rows{%s} = %v, want %v", target, got, want)
		}
	}
	if testutil.ToFloat64(retentionPartitionsCreated) != 2 || testutil.ToFloat64(retentionPartitionsDropped) != 1 {
		t.Error("partition counters not updated")
	}
	if testutil.ToFloat64(retentionErrors) != errsBefore+1 || testutil.ToFloat64(retentionLastSuccess) != 1000 {
		t.Error("errors / last success not updated")
	}
	// skipped：只刷新时间戳
	retentionReport{Skipped: true}.observe(time.Unix(2000, 0))
	if testutil.ToFloat64(retentionLastSuccess) != 2000 || testutil.ToFloat64(retentionRows.WithLabelValues("jobs")) != 4 {
		t.Error("skipped report must only bump the timestamp")
	}
}

func TestRetentionIntegration(t *testing.T) {
	dsn, admin := os.Getenv("IT_DATABASE_URL"), os.Getenv("IT_ADMIN_URL")
	if dsn == "" || admin == "" {
		t.Skip("IT_DATABASE_URL / IT_ADMIN_URL not set (run platform/db/maintenance/ci.sh it)")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	adm, err := pgxpool.New(ctx, admin)
	if err != nil {
		t.Fatal(err)
	}
	defer adm.Close()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()

	// 造数据（超级用户）：一条 2 天前已投递的 payment outbox 行；一条 30 天前的 analytics inbox 行；
	// 删掉 order_status_history 下个月的分区，看维护进程会不会补回来
	if _, err := adm.Exec(ctx, `
		INSERT INTO payment_svc.outbox (aggregate_type, aggregate_id, event_type, payload, status, published_at, created_at)
		VALUES ('payment', uuidv7(), 'payment.succeeded', '{}', 'published', now() - interval '2 days', now() - interval '2 days')`); err != nil {
		t.Fatal(err)
	}
	if _, err := adm.Exec(ctx, `
		INSERT INTO analytics_svc.inbox (event_id, event_type, topic, kafka_partition, kafka_offset, received_at)
		VALUES (uuidv7(), 'order.created', 't', 0, 0, now() - interval '30 days')`); err != nil {
		t.Fatal(err)
	}
	next := time.Now().UTC().AddDate(0, 1, 0).Format("200601")
	if _, err := adm.Exec(ctx, `DROP TABLE IF EXISTS order_svc.order_status_history_p`+next); err != nil {
		t.Fatal(err)
	}

	rep, err := runOnce(ctx, pool)
	if err != nil {
		t.Fatalf("run_retention as maintenance_svc: %v", err)
	}
	if rep.Skipped || len(rep.Errors) != 0 {
		t.Fatalf("unexpected report: %+v", rep)
	}
	if rep.OutboxArchived["payment_svc"] < 1 || rep.InboxDeleted["analytics_svc"] < 1 || rep.PartitionsCreated < 1 {
		t.Fatalf("report did not cover registered tables: %+v", rep)
	}
	var archived, jobs int
	var exists bool
	if err := adm.QueryRow(ctx, `SELECT (SELECT count(*) FROM payment_svc.outbox_archive),
	                                    (SELECT count(*) FROM ops.jobs WHERE job_name = 'ops.retention' AND status = 'succeeded'),
	                                    to_regclass('order_svc.order_status_history_p'||$1) IS NOT NULL`, next).
		Scan(&archived, &jobs, &exists); err != nil {
		t.Fatal(err)
	}
	if archived < 1 || jobs < 1 || !exists {
		t.Fatalf("archive rows %d, job records %d, partition recreated %v", archived, jobs, exists)
	}
	// maintenance_svc 不能直接读写任何服务的表
	if _, err := pool.Exec(ctx, `SELECT 1 FROM payment_svc.outbox LIMIT 1`); err == nil {
		t.Fatal("maintenance_svc must not read service tables directly")
	}
}
