// analytics 消费者的测试。
//
//	单元部分：非法事件（缺 event-type、message-id 不是 UUID、payload 不是 JSON）在写库前被拒绝，不需要数据库。
//	集成部分：设置 IT_DATABASE_URL（analytics_svc 登录角色）与 IT_ADMIN_URL 时运行（services/analytics/ci.sh it），
//	用本服务自己的角色执行 processBatch：同批重复事件只计一次、跨批重放是 duplicate、日聚合金额正确。
package main

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/twmb/franz-go/pkg/kgo"
)

func rec(eventType, id, body string, ts time.Time) *kgo.Record {
	return &kgo.Record{Topic: "simple.order-events", Value: []byte(body), Timestamp: ts,
		Headers: []kgo.RecordHeader{{Key: "event-type", Value: []byte(eventType)}, {Key: "message-id", Value: []byte(id)}}}
}

func TestApplyRejectsInvalidBeforeTouchingDB(t *testing.T) {
	ok := uuid.NewString()
	for name, r := range map[string]*kgo.Record{
		"no event type": rec("", ok, `{"total_cents":1}`, time.Now()),
		"bad id":        rec("order.created", "not-a-uuid", `{"total_cents":1}`, time.Now()),
		"bad json":      rec("order.created", ok, `{`, time.Now()),
	} {
		t.Run(name, func(t *testing.T) {
			// tx 为 nil：如果校验没有先于写库执行，这里会 panic
			res, err := apply(context.Background(), nil, r, header(r, "event-type"), header(r, "message-id"))
			if res != "invalid" || !errors.Is(err, errInvalid) {
				t.Fatalf("apply = %q, %v", res, err)
			}
		})
	}
}

func TestProcessBatchIntegration(t *testing.T) {
	dsn, admin := os.Getenv("IT_DATABASE_URL"), os.Getenv("IT_ADMIN_URL")
	if dsn == "" || admin == "" {
		t.Skip("IT_DATABASE_URL / IT_ADMIN_URL not set (run services/analytics/ci.sh it)")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	adm, err := pgxpool.New(ctx, admin)
	if err != nil {
		t.Fatal(err)
	}
	defer adm.Close()

	// 用一个不会和其他数据冲突的日期（2001-01-01 UTC）
	day := time.Date(2001, 1, 1, 12, 0, 0, 0, time.UTC)
	a, b := uuid.NewString(), uuid.NewString()
	batch := []*kgo.Record{
		rec("order.created", a, `{"total_cents":150}`, day),
		rec("order.created", b, `{"total_cents":250}`, day),
		rec("order.created", a, `{"total_cents":150}`, day), // 同批重复
		rec("order.created", "bad", `{}`, day),              // 非法：跳过，不影响整批
	}
	if err := processBatch(ctx, pool, batch); err != nil {
		t.Fatalf("processBatch as analytics_svc: %v", err)
	}
	if err := processBatch(ctx, pool, batch[:1]); err != nil { // 跨批重放
		t.Fatalf("replay: %v", err)
	}
	var events, amount int64
	if err := adm.QueryRow(ctx, `SELECT events, amount_cents FROM analytics_svc.order_events_daily
	                              WHERE day = '2001-01-01' AND event_type = 'order.created'`).Scan(&events, &amount); err != nil {
		t.Fatal(err)
	}
	if events != 2 || amount != 400 {
		t.Fatalf("daily aggregate = %d events / %d cents, want 2 / 400", events, amount)
	}
}
