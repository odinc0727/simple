package platform

import (
	"context"
	"testing"
	"time"
)

func TestNewRedisClusterEmpty(t *testing.T) {
	if NewRedisCluster(" , ", "", "t") != nil {
		t.Fatal("empty address list must disable redis")
	}
}

func TestRedisBreaker(t *testing.T) {
	now := time.Unix(1000, 0)
	b := NewRedisBreaker(2 * time.Second)
	b.now = func() time.Time { return now }
	if !b.Allow() {
		t.Fatal("new breaker must be closed")
	}
	b.Fail()
	if b.Allow() {
		t.Fatal("breaker must be open right after a failure")
	}
	now = now.Add(2 * time.Second)
	if !b.Allow() {
		t.Fatal("breaker must close after cooldown")
	}
}

// 不可达地址：调用必须在短超时内返回错误，而不是挂住请求（降级前提）。
func TestRedisClusterUnreachableFailsFast(t *testing.T) {
	c := NewRedisCluster("127.0.0.1:1", "", "t")
	defer c.Close()
	start := time.Now()
	if err := c.Get(context.Background(), "k").Err(); err == nil {
		t.Fatal("expected error from unreachable redis")
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Fatalf("unreachable redis took %s, expected fast failure", d)
	}
}
