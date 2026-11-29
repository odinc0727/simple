// 客户读路径（ListCustomerOrders / GetOrderTimeline）的测试。
//
//	单元部分：参数校验与 limit 取值，不需要数据库。
//	集成部分：设置 IT_DATABASE_URL（order_svc 登录角色）与 IT_ADMIN_URL（超级用户，只用来造数据）时运行，
//	由 services/order/ci.sh it 用 platform/db/testdb.sh 起的临时库执行；用 order_svc 角色连接，
//	证明这两个 RPC 只靠本服务自己的授权（services/order/migrations/0027）就能完成，不依赖 BFF 的 RLS 策略。
package main

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestClampLimit(t *testing.T) {
	for in, want := range map[int32]int32{-1: 20, 0: 20, 1: 1, 20: 20, 50: 50, 51: 50, 1000: 50} {
		if got := clampLimit(in); got != want {
			t.Errorf("clampLimit(%d) = %d, want %d", in, got, want)
		}
	}
}

func TestReadPathsRejectBadIDs(t *testing.T) {
	s := &orderService{} // 校验在访问数据库之前，db 为 nil 也不会被用到
	ctx := context.Background()
	const ok = "019abb00-0000-7000-8000-000000000001"
	if _, err := s.ListCustomerOrders(ctx, "nope", 10); status.Code(err) != codes.InvalidArgument {
		t.Errorf("ListCustomerOrders bad customer: %v", err)
	}
	if _, err := s.GetOrderTimeline(ctx, "nope", ok); status.Code(err) != codes.InvalidArgument {
		t.Errorf("GetOrderTimeline bad order: %v", err)
	}
	if _, err := s.GetOrderTimeline(ctx, ok, ""); status.Code(err) != codes.InvalidArgument {
		t.Errorf("GetOrderTimeline bad customer: %v", err)
	}
}

func TestReadPathsIntegration(t *testing.T) {
	dsn, admin := os.Getenv("IT_DATABASE_URL"), os.Getenv("IT_ADMIN_URL")
	if dsn == "" || admin == "" {
		t.Skip("IT_DATABASE_URL / IT_ADMIN_URL not set (run services/order/ci.sh it)")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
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

	// 造数据：一个新客户，3 笔订单（最后一笔推进到 paid，产生 2 条状态历史）；另一个客户用来测归属
	var cust, other, prod string
	if err := adm.QueryRow(ctx, `INSERT INTO catalog.customers (email, name) VALUES ('it-'||uuidv7()||'@example.org', 'it') RETURNING id::text`).Scan(&cust); err != nil {
		t.Fatal(err)
	}
	if err := adm.QueryRow(ctx, `SELECT id::text FROM catalog.customers WHERE id <> $1 ORDER BY id LIMIT 1`, cust).Scan(&other); err != nil {
		t.Fatal(err)
	}
	if err := adm.QueryRow(ctx, `SELECT id::text FROM catalog.products ORDER BY id LIMIT 1`).Scan(&prod); err != nil {
		t.Fatal(err)
	}
	var ids []string
	for i := 1; i <= 3; i++ {
		var id string
		if err := adm.QueryRow(ctx, `INSERT INTO order_svc.orders (customer_id, subtotal_cents, total_cents) VALUES ($1, $2, $2) RETURNING id::text`,
			cust, 100*i).Scan(&id); err != nil {
			t.Fatal(err)
		}
		if _, err := adm.Exec(ctx, `INSERT INTO order_svc.order_items (order_id, product_id, quantity, unit_price_cents) VALUES ($1, $2, $3, 100)`,
			id, prod, i); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	if _, err := adm.Exec(ctx, `UPDATE order_svc.orders SET status = 'paid' WHERE id = $1`, ids[2]); err != nil {
		t.Fatal(err)
	}

	s := &orderService{db: pool}
	got, err := s.ListCustomerOrders(ctx, cust, 2)
	if err != nil {
		t.Fatalf("ListCustomerOrders as order_svc: %v", err)
	}
	if len(got) != 2 || got[0].OrderId != ids[2] || got[1].OrderId != ids[1] {
		t.Fatalf("want newest 2 orders [%s %s], got %v", ids[2], ids[1], got)
	}
	if got[0].Status != "paid" || got[0].ItemCount != 3 || got[0].TotalCents != 300 {
		t.Errorf("summary mismatch: %+v", got[0])
	}
	if all, _ := s.ListCustomerOrders(ctx, cust, 0); len(all) != 3 {
		t.Errorf("limit 0 (=20) should return all 3, got %d", len(all))
	}

	tl, err := s.GetOrderTimeline(ctx, ids[2], cust)
	if err != nil {
		t.Fatalf("GetOrderTimeline as order_svc: %v", err)
	}
	if len(tl) != 2 || tl[0].ToStatus != "created" || tl[0].FromStatus != "" || tl[1].FromStatus != "created" || tl[1].ToStatus != "paid" {
		t.Fatalf("timeline mismatch: %v", tl)
	}
	// 归属：别的客户查不到（空列表，而不是错误）
	if tl, err := s.GetOrderTimeline(ctx, ids[2], other); err != nil || len(tl) != 0 {
		t.Fatalf("foreign customer must see empty timeline, got %v %v", tl, err)
	}
}
