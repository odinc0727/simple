// order 错误映射的单元测试：gRPC 状态 → HTTP 状态（REST 网关），数据库错误 → gRPC 状态（不泄露 SQL 细节）。
//
//	go test ./services/order/
package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5/pgconn"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestWriteStatusErr(t *testing.T) {
	for _, tc := range []struct {
		code       codes.Code
		http       int
		retryAfter bool
	}{
		{codes.InvalidArgument, http.StatusBadRequest, false},
		{codes.NotFound, http.StatusNotFound, false},
		{codes.FailedPrecondition, http.StatusConflict, false}, // 库存不足
		{codes.PermissionDenied, http.StatusForbidden, false},  // 风控拒单
		{codes.ResourceExhausted, http.StatusTooManyRequests, true},
		{codes.Unavailable, http.StatusServiceUnavailable, true},
		{codes.DeadlineExceeded, http.StatusGatewayTimeout, false},
		{codes.Internal, http.StatusInternalServerError, false},
		{codes.Unknown, http.StatusInternalServerError, false}, // 未列出的状态一律 500
	} {
		t.Run(tc.code.String(), func(t *testing.T) {
			rec := httptest.NewRecorder()
			writeStatusErr(rec, status.Error(tc.code, "boom"))
			if rec.Code != tc.http {
				t.Fatalf("HTTP %d, want %d", rec.Code, tc.http)
			}
			if got := rec.Header().Get("Retry-After") != ""; got != tc.retryAfter {
				t.Fatalf("Retry-After present=%v, want %v", got, tc.retryAfter)
			}
			var body map[string]string
			if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil || body["code"] != tc.code.String() || body["error"] != "boom" {
				t.Fatalf("body=%s err=%v", rec.Body.String(), err)
			}
		})
	}
}

func TestMapDBErr(t *testing.T) {
	s := &orderService{}
	ctx := context.Background()

	quota := &pgconn.PgError{Code: "P0001", Message: "order_quota_exceeded: 30 orders per minute"}
	if st := status.Convert(s.mapDBErr(ctx, quota)); st.Code() != codes.ResourceExhausted {
		t.Fatalf("quota: %v", st)
	}
	fk := &pgconn.PgError{Code: "23503", Message: "unknown product"}
	if st := status.Convert(s.mapDBErr(ctx, fk)); st.Code() != codes.InvalidArgument {
		t.Fatalf("foreign key: %v", st)
	}
	// 其他错误：对外只给通用信息 + trace_id，约束名 / SQL 原文只进日志（演练中发现过泄露）
	leak := &pgconn.PgError{Code: "23505", Message: `duplicate key value violates unique constraint "orders_pkey"`}
	st := status.Convert(s.mapDBErr(ctx, leak))
	if st.Code() != codes.Internal || strings.Contains(st.Message(), "orders_pkey") || !strings.HasPrefix(st.Message(), "internal error (trace_id=") {
		t.Fatalf("generic: %v", st)
	}
	if st := status.Convert(s.mapDBErr(ctx, errors.New("conn reset"))); st.Code() != codes.Internal {
		t.Fatalf("non-pg error: %v", st)
	}
}
