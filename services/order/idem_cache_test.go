package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"

	"simple/internal/platform"
)

// memKV：内存版 kv；fail=true 时所有操作返回连接错误（模拟 Redis 宕机）。
type memKV struct {
	m     map[string]string
	fail  bool
	calls int
}

func (k *memKV) Get(ctx context.Context, key string) *redis.StringCmd {
	k.calls++
	cmd := redis.NewStringCmd(ctx, "get", key)
	switch v, ok := k.m[key]; {
	case k.fail:
		cmd.SetErr(errors.New("dial tcp: connection refused"))
	case !ok:
		cmd.SetErr(redis.Nil)
	default:
		cmd.SetVal(v)
	}
	return cmd
}

func (k *memKV) Set(ctx context.Context, key string, value any, _ time.Duration) *redis.StatusCmd {
	k.calls++
	cmd := redis.NewStatusCmd(ctx, "set", key)
	if k.fail {
		cmd.SetErr(errors.New("dial tcp: connection refused"))
		return cmd
	}
	k.m[key] = value.(string)
	cmd.SetVal("OK")
	return cmd
}

func TestIdemCacheHitMiss(t *testing.T) {
	ctx := context.Background()
	kv := &memKV{m: map[string]string{}}
	c := &idemCache{rdb: kv, ttl: time.Hour, breaker: platform.NewRedisBreaker(time.Second)}
	cust := uuid.NewString()
	if _, ok := c.lookup(ctx, cust, "k1"); ok {
		t.Fatal("expected miss on empty cache")
	}
	id, _ := uuid.NewV7()
	c.store(ctx, cust, "k1", id)
	got, ok := c.lookup(ctx, cust, "k1")
	if !ok || got != id {
		t.Fatalf("expected hit %s, got %s ok=%v", id, got, ok)
	}
	// 不同客户同一个 key 不能互相命中
	if _, ok := c.lookup(ctx, uuid.NewString(), "k1"); ok {
		t.Fatal("key must be scoped by customer")
	}
	// 空 key 不访问 Redis
	before := kv.calls
	if _, ok := c.lookup(ctx, cust, ""); ok || kv.calls != before {
		t.Fatal("empty key must not touch redis")
	}
}

func TestIdemCacheDegradesWhenRedisDown(t *testing.T) {
	ctx := context.Background()
	kv := &memKV{m: map[string]string{}, fail: true}
	c := &idemCache{rdb: kv, ttl: time.Hour, breaker: platform.NewRedisBreaker(time.Minute)}
	if _, ok := c.lookup(ctx, "c", "k"); ok {
		t.Fatal("redis error must be treated as miss")
	}
	// 熔断打开：后续调用不再访问 Redis
	calls := kv.calls
	c.lookup(ctx, "c", "k")
	c.store(ctx, "c", "k", uuid.New())
	if kv.calls != calls {
		t.Fatalf("breaker open: expected no redis calls, got %d more", kv.calls-calls)
	}
}

func TestIdemCacheNilSafe(t *testing.T) {
	var c *idemCache
	if _, ok := c.lookup(context.Background(), "c", "k"); ok {
		t.Fatal("nil cache must miss")
	}
	c.store(context.Background(), "c", "k", uuid.New()) // 不 panic
}
