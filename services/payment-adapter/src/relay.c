/*
 * =============================================================================
 * relay.c —— payment_svc.outbox → RabbitMQ 投递线程（C23 + libpq + rabbitmq-c）
 * =============================================================================
 * 与 Go 版 relay（services/order/relay.go）语义一致：
 *   - BEGIN; SELECT ... FOR UPDATE SKIP LOCKED LIMIT 100：多实例并发安全
 *   - 逐条 basic.publish（persistent），开启 publisher confirms，收到 basic.ack 才标记 published
 *   - 失败：attempt_count+1、指数退避写回 available_at、超过 10 次标记 dead
 *   - message_id = outbox.id（消费端 inbox 去重键），type = event_type，routing key = event_type
 *   - 头 x-created-at-ms（毫秒）用于端到端延迟；traceparent 透传链路上下文
 *
 * rabbitmq-c 文档：https://github.com/alanxz/rabbitmq-c （API 说明见头文件 include/rabbitmq-c/amqp.h）
 * Publisher confirms：https://www.rabbitmq.com/docs/confirms#publisher-confirms
 * =============================================================================
 */
#include <libpq-fe.h>
#include <rabbitmq-c/amqp.h>
#include <rabbitmq-c/framing.h>
#include <rabbitmq-c/tcp_socket.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "common.h"
#include "otel.h"

constexpr int BATCH         = 100;
constexpr int MAX_ATTEMPTS  = 10;
constexpr amqp_channel_t CH = 1;

static void sleep_ms(int ms) {
        struct timespec ts = {.tv_sec = ms / 1'000, .tv_nsec = (long)(ms % 1'000) * 1'000'000};
        nanosleep(&ts, nullptr);
}

[[nodiscard]] static bool rpc_ok(amqp_connection_state_t conn, const char* what) {
        amqp_rpc_reply_t r = amqp_get_rpc_reply(conn);
        if (r.reply_type == AMQP_RESPONSE_NORMAL) return true;
        log_json("ERROR", "amqp rpc failed", "\"op\":\"%s\",\"reply_type\":%d", what, (int)r.reply_type);
        return false;
}

/* 建立 AMQP 连接 + channel + confirm 模式，并声明业务交换机（参数与其他服务一致） */
[[nodiscard]] static amqp_connection_state_t amqp_open(void) {
        amqp_connection_state_t conn = amqp_new_connection();
        amqp_socket_t* sock          = amqp_tcp_socket_new(conn);
        struct timeval tv            = {.tv_sec = 5};
        if (sock == nullptr ||
            amqp_socket_open_noblock(sock, g_cfg.amqp_host, g_cfg.amqp_port, &tv) != AMQP_STATUS_OK) {
                amqp_destroy_connection(conn);
                return nullptr;
        }
        amqp_table_entry_t props[1] = {
                {.key   = amqp_cstring_bytes("connection_name"),
                 .value = {.kind = AMQP_FIELD_KIND_UTF8, .value.bytes = amqp_cstring_bytes("payment-adapter")}}};
        amqp_table_t client_props = {.num_entries = 1, .entries = props};
        amqp_rpc_reply_t r = amqp_login_with_properties(conn, "/", 0, 131'072, 10, &client_props,
                                                        AMQP_SASL_METHOD_PLAIN, g_cfg.amqp_user, g_cfg.amqp_pass);
        if (r.reply_type != AMQP_RESPONSE_NORMAL) goto fail;
        amqp_channel_open(conn, CH);
        if (!rpc_ok(conn, "channel.open")) goto fail;
        amqp_exchange_declare(conn, CH, amqp_cstring_bytes("simple.events"), amqp_cstring_bytes("topic"), 0, 1, 0, 0,
                              amqp_empty_table);
        if (!rpc_ok(conn, "exchange.declare")) goto fail;
        amqp_confirm_select(conn, CH);
        if (!rpc_ok(conn, "confirm.select")) goto fail;
        return conn;
fail:
        amqp_destroy_connection(conn);
        return nullptr;
}

static void amqp_close(amqp_connection_state_t conn) {
        if (conn == nullptr) return;
        amqp_channel_close(conn, CH, AMQP_REPLY_SUCCESS);
        amqp_connection_close(conn, AMQP_REPLY_SUCCESS);
        amqp_destroy_connection(conn);
}

/* 发布一条消息并同步等待 broker 的 confirm；返回 true 表示 basic.ack */
[[nodiscard]] static bool publish_confirmed(amqp_connection_state_t conn, const char* id, const char* type,
                                            const char* payload, long long created_ms, const char* traceparent) {
        amqp_table_entry_t hdr[2];
        int n    = 0;
        hdr[n++] = (amqp_table_entry_t){.key   = amqp_cstring_bytes("x-created-at-ms"),
                                        .value = {.kind = AMQP_FIELD_KIND_I64, .value.i64 = created_ms}};
        if (traceparent != nullptr && *traceparent) {
                hdr[n++] = (amqp_table_entry_t){
                        .key   = amqp_cstring_bytes("traceparent"),
                        .value = {.kind = AMQP_FIELD_KIND_UTF8, .value.bytes = amqp_cstring_bytes(traceparent)}};
        }
        amqp_basic_properties_t p = {
                ._flags = AMQP_BASIC_CONTENT_TYPE_FLAG | AMQP_BASIC_DELIVERY_MODE_FLAG | AMQP_BASIC_MESSAGE_ID_FLAG |
                          AMQP_BASIC_TYPE_FLAG | AMQP_BASIC_TIMESTAMP_FLAG | AMQP_BASIC_APP_ID_FLAG |
                          AMQP_BASIC_HEADERS_FLAG,
                .content_type  = amqp_cstring_bytes("application/json"),
                .delivery_mode = AMQP_DELIVERY_PERSISTENT,
                .message_id    = amqp_cstring_bytes(id),
                .type          = amqp_cstring_bytes(type),
                .timestamp     = (uint64_t)(created_ms / 1'000),
                .app_id        = amqp_cstring_bytes("payment-adapter"),
                .headers       = {.num_entries = n, .entries = hdr},
        };
        if (amqp_basic_publish(conn, CH, amqp_cstring_bytes("simple.events"), amqp_cstring_bytes(type), 0, 0, &p,
                               amqp_cstring_bytes(payload)) != AMQP_STATUS_OK) {
                return false;
        }
        amqp_frame_t frame;
        struct timeval tv = {.tv_sec = 5};
        if (amqp_simple_wait_frame_noblock(conn, &frame, &tv) != AMQP_STATUS_OK) return false;
        return frame.frame_type == AMQP_FRAME_METHOD && frame.payload.method.id == AMQP_BASIC_ACK_METHOD;
}

static void exec_simple(PGconn* db, const char* sql) {
        PGresult* r = PQexec(db, sql);
        PQclear(r);
}

/*
 * 空闲等待：用 amqp_simple_wait_frame_noblock 代替 sleep。
 * rabbitmq-c 是“被动”心跳——只有在调用库函数读/写 socket 时才会发送/检查心跳帧
 * （见 amqp_simple_wait_frame_noblock 的说明：
 *   https://github.com/alanxz/rabbitmq-c/blob/master/include/rabbitmq-c/amqp.h ）。
 * 若空闲时只 sleep，broker 会在 2×heartbeat 后以 “missed heartbeats from client” 关闭连接
 * （https://www.rabbitmq.com/docs/heartbeats）。这里在等待期间驱动 socket，返回 false 表示连接已失效。
 */
static bool idle_wait(amqp_connection_state_t conn, int ms) {
        amqp_frame_t frame;
        struct timeval tv = {.tv_sec = ms / 1'000, .tv_usec = (ms % 1'000) * 1'000};
        int rc            = amqp_simple_wait_frame_noblock(conn, &frame, &tv);
        if (rc == AMQP_STATUS_TIMEOUT) return true;
        if (rc != AMQP_STATUS_OK) return false;
        /* 空闲时 broker 主动发来的方法帧：connection.close / channel.close 表示连接/信道失效 */
        if (frame.frame_type == AMQP_FRAME_METHOD && (frame.payload.method.id == AMQP_CONNECTION_CLOSE_METHOD ||
                                                      frame.payload.method.id == AMQP_CHANNEL_CLOSE_METHOD)) {
                return false;
        }
        return true;
}

/* 连接已损坏时只释放资源，不再尝试优雅 close（避免在坏 socket 上阻塞） */
static void amqp_close_dead(amqp_connection_state_t conn) {
        if (conn != nullptr) amqp_destroy_connection(conn);
}

/* 处理一批，返回本批条数；<0 表示出错 */
static int relay_once(PGconn* db, amqp_connection_state_t* conn) {
        exec_simple(db, "BEGIN");
        char limit[8];
        snprintf(limit, sizeof limit, "%d", BATCH);
        const char* params[1] = {limit};
        PGresult* rows        = PQexecParams(
                db,
                "SELECT id::text, event_type, payload::text, (extract(epoch FROM created_at) * 1000)::bigint, "
                "       coalesce(headers->>'traceparent', '') "
                "  FROM payment_svc.outbox "
                " WHERE status = 'pending' AND available_at <= clock_timestamp() "
                " ORDER BY available_at, id LIMIT $1::int FOR UPDATE SKIP LOCKED",
                1, nullptr, params, nullptr, nullptr, 0);
        if (PQresultStatus(rows) != PGRES_TUPLES_OK) {
                PQclear(rows);
                exec_simple(db, "ROLLBACK");
                return -1;
        }
        int n = PQntuples(rows);
        for (int i = 0; i < n; i++) {
                const char* id = PQgetvalue(rows, i, 0);
                /* PRODUCER span（OTel 消息语义约定 "publish <destination>"），父为 outbox 行里的 traceparent；
                 * AMQP 头写入本 span 的 traceparent，消费者 span 即挂在其下
                 * https://opentelemetry.io/docs/specs/semconv/messaging/messaging-spans/ */
                char span_name[96], tp[56];
                snprintf(span_name, sizeof span_name, "publish %s", PQgetvalue(rows, i, 1));
                struct otel_span span;
                otel_span_start(&span, PQgetvalue(rows, i, 4), span_name, OTEL_KIND_PRODUCER);
                otel_span_attr_str(&span, "messaging.system", "rabbitmq");
                otel_span_attr_str(&span, "messaging.destination.name", "simple.events");
                otel_span_attr_str(&span, "messaging.message.id", id);
                otel_traceparent(&span, tp);
                bool ok =
                        *conn != nullptr && publish_confirmed(*conn, id, PQgetvalue(rows, i, 1), PQgetvalue(rows, i, 2),
                                                              atoll(PQgetvalue(rows, i, 3)), tp);
                if (!ok) otel_span_error(&span, "publish not confirmed");
                otel_span_end(&span);
                const char* p1[1] = {id};
                if (ok) {
                        PQclear(PQexecParams(db,
                                             "UPDATE payment_svc.outbox SET status='published', "
                                             "published_at=clock_timestamp() WHERE id=$1::uuid",
                                             1, nullptr, p1, nullptr, nullptr, 0));
                        atomic_fetch_add(&g_metrics.outbox_published, 1);
                } else {
                        char max_attempts[8];
                        snprintf(max_attempts, sizeof max_attempts, "%d", MAX_ATTEMPTS);
                        const char* p2[2] = {id, max_attempts};
                        PQclear(PQexecParams(db,
                                             "UPDATE payment_svc.outbox SET attempt_count = attempt_count + 1, "
                                             "last_error = 'publish not confirmed', "
                                             "available_at = clock_timestamp() + make_interval(secs => least(power(2, "
                                             "attempt_count + 1), 300)), "
                                             "status = CASE WHEN attempt_count + 1 >= $2::int THEN 'dead' ELSE "
                                             "'pending' END WHERE id = $1::uuid",
                                             2, nullptr, p2, nullptr, nullptr, 0));
                        atomic_fetch_add(&g_metrics.outbox_failed, 1);
                        log_json("WARN", "outbox publish not confirmed; will retry with backoff", "\"event_id\":\"%s\"",
                                 id);
                        /* 连接可能已损坏：释放，下一轮重连 */
                        amqp_close_dead(*conn);
                        *conn = nullptr;
                        atomic_store(&g_metrics.amqp_connected, false);
                }
        }
        PQclear(rows);
        exec_simple(db, "COMMIT");
        return n;
}

void* relay_main(void* arg) {
        (void)arg;
        PGconn* db                   = nullptr;
        amqp_connection_state_t conn = nullptr;
        int backoff_ms               = 200;
        log_json("INFO", "outbox relay started", "\"interval_ms\":%d", g_cfg.relay_interval_ms);

        while (!atomic_load(&g_stopping)) {
                if (db == nullptr || PQstatus(db) != CONNECTION_OK) {
                        if (db != nullptr) PQfinish(db);
                        db = pg_connect();
                        atomic_store(&g_metrics.relay_db_connected, PQstatus(db) == CONNECTION_OK);
                }
                if (conn == nullptr) {
                        conn = amqp_open();
                        atomic_store(&g_metrics.amqp_connected, conn != nullptr);
                        if (conn != nullptr) log_json("INFO", "amqp connected", nullptr);
                }
                if (PQstatus(db) != CONNECTION_OK || conn == nullptr) {
                        sleep_ms(backoff_ms);
                        backoff_ms = backoff_ms * 2 > 10'000 ? 10'000 : backoff_ms * 2;
                        continue;
                }
                backoff_ms = 200;

                int n = relay_once(db, &conn);
                /* 刷新积压指标 */
                PGresult* r = PQexec(db, "SELECT count(*) FROM payment_svc.outbox WHERE status = 'pending'");
                if (PQresultStatus(r) == PGRES_TUPLES_OK)
                        atomic_store(&g_metrics.outbox_pending, atoll(PQgetvalue(r, 0, 0)));
                PQclear(r);
                if (n < BATCH && conn != nullptr && !idle_wait(conn, g_cfg.relay_interval_ms)) {
                        log_json("WARN", "amqp connection lost while idle; reconnecting", nullptr);
                        amqp_close_dead(conn);
                        conn = nullptr;
                        atomic_store(&g_metrics.amqp_connected, false);
                } else if (n < BATCH && conn == nullptr) {
                        sleep_ms(g_cfg.relay_interval_ms);
                }
        }
        /* 停机时当前批已提交；关闭连接 */
        amqp_close(conn);
        if (db != nullptr) PQfinish(db);
        log_json("INFO", "outbox relay stopped", nullptr);
        return nullptr;
}
