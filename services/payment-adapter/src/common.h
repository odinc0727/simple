/*
 * payment-adapter 公共声明（C23）
 *
 * C23 特性使用：nullptr、bool/true/false 关键字、constexpr、[[nodiscard]]、
 * thread_local 关键字、数字分隔符 1'000。GCC 15 对 C23 的支持：
 *   https://gcc.gnu.org/projects/c-status.html
 *   https://en.cppreference.com/w/c/23
 */
#ifndef PAYMENT_ADAPTER_COMMON_H
#define PAYMENT_ADAPTER_COMMON_H

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

/* ---- 全局停机标志：SIGTERM/SIGINT 时置 true ---- */
extern atomic_bool g_stopping;

/* ---- Prometheus 指标（无锁原子计数器，/metrics 时渲染为文本格式） ----
 * 文本格式规范：https://prometheus.io/docs/instrumenting/exposition_formats/ */
struct metrics {
        atomic_uint_fast64_t callbacks_total;         /* 收到的回调总数 */
        atomic_uint_fast64_t callbacks_bad_signature; /* 验签失败 */
        atomic_uint_fast64_t callbacks_bad_request;   /* 报文非法 */
        atomic_uint_fast64_t callbacks_duplicate;     /* 重放（幂等命中） */
        atomic_uint_fast64_t callbacks_db_error;      /* 数据库错误 */
        atomic_uint_fast64_t outbox_published;        /* relay 投递成功 */
        atomic_uint_fast64_t outbox_failed;           /* relay 投递失败 */
        atomic_int_fast64_t outbox_pending;           /* 最近一次观测到的待投递数 */
        atomic_bool amqp_connected;
        atomic_bool relay_db_connected;
};
extern struct metrics g_metrics;

/* 配置（来自环境变量） */
struct config {
        const char* database_url; /* libpq 连接串 */
        const char* amqp_host;
        int amqp_port;
        const char* amqp_user;
        const char* amqp_pass;
        const char* hmac_secret; /* 与支付渠道约定的 HMAC-SHA256 密钥 */
        int http_port;
        int relay_interval_ms;
};
extern struct config g_cfg;

/* relay.c：outbox → RabbitMQ 投递线程入口 */
void* relay_main(void* arg);

/* 连接 PostgreSQL：在 DATABASE_URL 之上强制连接超时与 TCP keepalive（见 main.c pg_connect 注释） */
typedef struct pg_conn PGconn;
[[nodiscard]] PGconn* pg_connect(void);

/* 工具：读取环境变量，空则返回默认值 */
[[nodiscard]] const char* env_or(const char* key, const char* def);

/* 结构化 JSON 日志（一行一条），level: INFO/WARN/ERROR */
void log_json(const char* level, const char* msg, const char* kv_fmt, ...) __attribute__((format(printf, 3, 4)));

#endif
