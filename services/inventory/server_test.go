// inventory 的测试。
//
//	单元部分：GetAvailability 的参数校验 / 去重，不需要数据库。
//	集成部分：设置 IT_DATABASE_URL（inventory_svc 登录角色）与 IT_ADMIN_URL（超级用户，只用来核对期望值）时运行，
//	由 services/inventory/ci.sh it 用 platform/db/testdb.sh 起的临时库执行。
package main

import (
	"context"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	inventoryv1 "simple/contracts/inventory/v1"
)

func TestDedupeUUIDs(t *testing.T) {
	a, b := "019ABB00-0000-7000-8000-000000000001", "019abb00-0000-7000-8000-000000000002"
	got, err := dedupeUUIDs([]string{a, b, "019abb00-0000-7000-8000-000000000001"}, 10)
	if err != nil || len(got) != 2 || got[0] != "019abb00-0000-7000-8000-000000000001" || got[1] != b {
		t.Fatalf("dedupe = %v, %v", got, err)
	}
	if _, err := dedupeUUIDs([]string{"x"}, 10); status.Code(err) != codes.InvalidArgument {
		t.Errorf("bad id: %v", err)
	}
	var many []string
	for i := 0; i < 3; i++ {
		many = append(many, fmt.Sprintf("019abb00-0000-7000-8000-%012d", i))
	}
	if _, err := dedupeUUIDs(many, 2); status.Code(err) != codes.InvalidArgument {
		t.Errorf("too many ids: %v", err)
	}
}

func TestGetAvailabilityEmpty(t *testing.T) {
	resp, err := (&inventoryServer{}).GetAvailability(context.Background(), &inventoryv1.GetAvailabilityRequest{})
	if err != nil || len(resp.Items) != 0 {
		t.Fatalf("empty request: %v %v", resp, err)
	}
}

func TestGetAvailabilityIntegration(t *testing.T) {
	dsn, admin := os.Getenv("IT_DATABASE_URL"), os.Getenv("IT_ADMIN_URL")
	if dsn == "" || admin == "" {
		t.Skip("IT_DATABASE_URL / IT_ADMIN_URL not set (run services/inventory/ci.sh it)")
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

	// 期望值由超级用户直接算：每个有库存的商品各仓 on_hand - reserved 之和
	rows, err := adm.Query(ctx, `SELECT product_id::text, sum(on_hand - reserved)::bigint FROM inventory_svc.stock GROUP BY 1 ORDER BY 1 LIMIT 5`)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]int64{}
	var ids []string
	for rows.Next() {
		var id string
		var n int64
		if err := rows.Scan(&id, &n); err != nil {
			t.Fatal(err)
		}
		want[id] = n
		ids = append(ids, id)
	}
	rows.Close()
	if len(ids) == 0 {
		t.Fatal("seed data has no stock rows")
	}
	unknown := "019abb00-0000-7000-8000-ffffffffffff"
	req := append([]string{unknown}, ids...)
	req = append(req, ids[0]) // 重复 id 只返回一次

	resp, err := (&inventoryServer{db: pool}).GetAvailability(ctx, &inventoryv1.GetAvailabilityRequest{ProductIds: req})
	if err != nil {
		t.Fatalf("GetAvailability as inventory_svc: %v", err)
	}
	if len(resp.Items) != len(ids)+1 || resp.Items[0].ProductId != unknown || resp.Items[0].Available != 0 {
		t.Fatalf("unexpected response: %v", resp.Items)
	}
	for i, it := range resp.Items[1:] {
		if it.ProductId != ids[i] || it.Available != want[ids[i]] {
			t.Errorf("item %d = %s/%d, want %s/%d", i, it.ProductId, it.Available, ids[i], want[ids[i]])
		}
	}
}
