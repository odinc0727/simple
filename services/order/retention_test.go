package main

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
)

// 过程返回的报告（ops.run_retention 的 p_report）能被解析，并正确累加到指标上
func TestRetentionReportObserve(t *testing.T) {
	raw := `{"errors": [], "skipped": false, "jobs_deleted": 100,
	  "inbox_deleted": {"order_svc": 0, "analytics_svc": 5000, "inventory_svc": 0, "notification_svc": 3000},
	  "archive_cutoff": "2026-08-01", "partitions_created": 0,
	  "partitions_dropped": ["ops.outbox_archive_p202606"], "payment_outbox_archived": 5000}`
	var r retentionReport
	if err := json.Unmarshal([]byte(raw), &r); err != nil {
		t.Fatal(err)
	}
	if got := r.total(); got != 13100 {
		t.Fatalf("total = %d, want 13100", got)
	}
	before := testutil.ToFloat64(retentionRows.WithLabelValues("inbox_analytics_svc"))
	beforeDropped := testutil.ToFloat64(retentionPartitionsDropped)
	r.observe(time.Unix(1_800_000_000, 0))
	if d := testutil.ToFloat64(retentionRows.WithLabelValues("inbox_analytics_svc")) - before; d != 5000 {
		t.Fatalf("inbox_analytics_svc += %v, want 5000", d)
	}
	if d := testutil.ToFloat64(retentionPartitionsDropped) - beforeDropped; d != 1 {
		t.Fatalf("partitions dropped += %v, want 1", d)
	}
	if v := testutil.ToFloat64(retentionLastSuccess); v != 1_800_000_000 {
		t.Fatalf("last success = %v", v)
	}
}

// skipped（另一副本持锁）只刷新“最近成功时间”，不动计数
func TestRetentionReportSkipped(t *testing.T) {
	before := testutil.ToFloat64(retentionRows.WithLabelValues("jobs"))
	retentionReport{Skipped: true, JobsDeleted: 7}.observe(time.Unix(1_800_000_100, 0))
	if testutil.ToFloat64(retentionRows.WithLabelValues("jobs")) != before {
		t.Fatal("skipped report must not add rows")
	}
	if v := testutil.ToFloat64(retentionLastSuccess); v != 1_800_000_100 {
		t.Fatalf("last success = %v", v)
	}
}
