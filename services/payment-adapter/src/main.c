/*
 * =============================================================================
 * payment-adapter —— 支付渠道回调适配器（C23）
 * =============================================================================
 * 职责：
 *   1. 接收（模拟的）支付渠道异步回调：POST /v1/payments/callback
 *        请求头 X-Signature: hex(HMAC-SHA256(secret, body))
 *        请求体 {"order_id":"<uuid>","amount_cents":123,"status":"succeeded|failed","provider_txn_id":"..."}
 *   2. 常量时间比较验签（CRYPTO_memcmp），防止时序攻击
 *   3. 调用存储函数 payment_svc.record_payment()：同一事务写支付记录 + outbox；
 *      渠道流水号唯一约束保证“回调重放”幂等（返回 200 + duplicate=true）
 *   4. 后台 relay 线程把 payment_svc.outbox 投递到 RabbitMQ（publisher confirms），见 relay.c
 *
 * 运维端点：GET /healthz（存活）、GET /readyz（DB + AMQP + 非停机）、GET /metrics（Prometheus）
 * 线程转储：docker compose exec payment-adapter eu-stack -p 1（需要 cap_add: SYS_PTRACE）
 *
 * 依赖与文档：
 *   libmicrohttpd 1.0   https://www.gnu.org/software/libmicrohttpd/manual/libmicrohttpd.html
 *   libpq               https://www.postgresql.org/docs/current/libpq.html
 *   OpenSSL EVP_Q_mac   https://docs.openssl.org/3.0/man3/EVP_MAC/
 *   jansson             https://jansson.readthedocs.io/
 *   rabbitmq-c          https://github.com/alanxz/rabbitmq-c
 * =============================================================================
 */
#include <ctype.h>
#include <errno.h>
#include <inttypes.h>
#include <jansson.h>
#include <libpq-fe.h>
#include <microhttpd.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "common.h"
#include "otel.h"

atomic_bool g_stopping = false;
struct metrics g_metrics;
struct config g_cfg;

constexpr size_t MAX_BODY = 64 * 1'024; /* 回调报文上限 64 KiB，防止内存耗尽 */

/* ---------------------------------------------------------------------------
 * pg_connect：PQconnectdbParams + expand_dbname，DATABASE_URL 中的参数保留，额外指定：
 *   connect_timeout=5     —— 不设时 libpq 无限等待：数据库容器重建换了 IP 时，连到旧地址的 SYN 无人应答，
 *                            relay 线程曾因此永久阻塞在 PQconnectdb（实测，2026-11-26）
 *   keepalives_idle/interval/count —— 对端消失（节点 / sidecar 故障）时数十秒内发现死连接
 *   https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-PARAMKEYWORDS
 *   https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-PQCONNECTDBPARAMS
 * 后面的关键字覆盖 dbname 展开出的同名参数，因此 URL 里写了 connect_timeout 也以这里为准。
 * ------------------------------------------------------------------------- */
PGconn* pg_connect(void) {
        const char* const keys[] = {
                "dbname", "connect_timeout", "keepalives", "keepalives_idle", "keepalives_interval", "keepalives_count",
                nullptr};
        const char* const vals[] = {g_cfg.database_url, "5", "1", "30", "10", "3", nullptr};
        return PQconnectdbParams(keys, vals, 1);
}

const char* env_or(const char* key, const char* def) {
        const char* v = getenv(key);
        return (v != nullptr && *v != '\0') ? v : def;
}

void log_json(const char* level, const char* msg, const char* kv_fmt, ...) {
        char kv[1024] = "";
        if (kv_fmt != nullptr) {
                va_list ap;
                va_start(ap, kv_fmt);
                vsnprintf(kv, sizeof kv, kv_fmt, ap);
                va_end(ap);
        }
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        struct tm tm;
        gmtime_r(&ts.tv_sec, &tm);
        char t[32];
        strftime(t, sizeof t, "%Y-%m-%dT%H:%M:%S", &tm);
        /* 一次 fprintf 输出整行，多线程下不会交错 */
        fprintf(stdout,
                "{\"time\":\"%s.%03ldZ\",\"level\":\"%s\",\"service\":\"payment-adapter\",\"msg\":\"%s\"%s%s}\n", t,
                ts.tv_nsec / 1'000'000, level, msg, kv[0] ? "," : "", kv);
        fflush(stdout);
}

/* ---------------------------------------------------------------------------
 * 每个 MHD 工作线程持有一条自己的数据库连接（thread_local，C23 关键字），无需加锁
 * ------------------------------------------------------------------------- */
static thread_local PGconn* tl_conn = nullptr;

[[nodiscard]] static PGconn* db(void) {
        if (tl_conn != nullptr && PQstatus(tl_conn) == CONNECTION_OK) return tl_conn;
        if (tl_conn != nullptr) {
                PQreset(tl_conn);
                if (PQstatus(tl_conn) == CONNECTION_OK) return tl_conn;
                PQfinish(tl_conn);
        }
        tl_conn = pg_connect();
        if (PQstatus(tl_conn) != CONNECTION_OK) {
                log_json("ERROR", "postgres connect failed", "\"err\":\"%s\"", "see server log");
        }
        return tl_conn;
}

/* ---------------------------------------------------------------------------
 * HMAC 验签
 * ------------------------------------------------------------------------- */
[[nodiscard]] static bool verify_signature(const char* body, size_t len, const char* sig_hex) {
        if (sig_hex == nullptr) return false;
        unsigned char mac[EVP_MAX_MD_SIZE];
        size_t mac_len = 0;
        if (EVP_Q_mac(nullptr, "HMAC", nullptr, "SHA256", nullptr, g_cfg.hmac_secret, strlen(g_cfg.hmac_secret),
                      (const unsigned char*)body, len, mac, sizeof mac, &mac_len) == nullptr) {
                return false;
        }
        if (strlen(sig_hex) != mac_len * 2) return false;
        unsigned char given[EVP_MAX_MD_SIZE];
        for (size_t i = 0; i < mac_len; i++) {
                unsigned int byte;
                if (sscanf(sig_hex + 2 * i, "%2x", &byte) != 1) return false;
                given[i] = (unsigned char)byte;
        }
        return CRYPTO_memcmp(mac, given, mac_len) == 0; /* 常量时间比较 */
}

/* ---------------------------------------------------------------------------
 * HTTP 处理
 * ------------------------------------------------------------------------- */
struct request_body {
        char* data;
        size_t len;
        bool too_large;
};

/* 记录本线程最近一次响应码，供 SERVER span 写 http.response.status_code（MHD 每个请求在同一线程内处理） */
static thread_local unsigned int tl_last_status;

static enum MHD_Result reply(struct MHD_Connection* c, unsigned int status, const char* ctype, const char* body) {
        tl_last_status         = status;
        struct MHD_Response* r = MHD_create_response_from_buffer_copy(strlen(body), body);
        MHD_add_response_header(r, "Content-Type", ctype);
        enum MHD_Result ret = MHD_queue_response(c, status, r);
        MHD_destroy_response(r);
        return ret;
}

static enum MHD_Result reply_json(struct MHD_Connection* c, unsigned int status, json_t* obj) {
        char* s             = json_dumps(obj, JSON_COMPACT);
        enum MHD_Result ret = reply(c, status, "application/json", s ? s : "{}");
        free(s);
        json_decref(obj);
        return ret;
}

static enum MHD_Result handle_metrics(struct MHD_Connection* c) {
        char buf[4096];
        snprintf(buf, sizeof buf,
                 "# HELP payment_callbacks_total 支付回调总数（按结果）\n"
                 "# TYPE payment_callbacks_total counter\n"
                 "payment_callbacks_total{result=\"received\"} %" PRIuFAST64
                 "\n"
                 "payment_callbacks_total{result=\"bad_signature\"} %" PRIuFAST64
                 "\n"
                 "payment_callbacks_total{result=\"bad_request\"} %" PRIuFAST64
                 "\n"
                 "payment_callbacks_total{result=\"duplicate\"} %" PRIuFAST64
                 "\n"
                 "payment_callbacks_total{result=\"db_error\"} %" PRIuFAST64
                 "\n"
                 "# HELP payment_outbox_published_total 已投递到 RabbitMQ 的 outbox 事件\n"
                 "# TYPE payment_outbox_published_total counter\n"
                 "payment_outbox_published_total %" PRIuFAST64
                 "\n"
                 "# TYPE payment_outbox_failed_total counter\n"
                 "payment_outbox_failed_total %" PRIuFAST64
                 "\n"
                 "# HELP payment_outbox_pending 最近一次观测到的待投递事件数\n"
                 "# TYPE payment_outbox_pending gauge\n"
                 "payment_outbox_pending %" PRIdFAST64
                 "\n"
                 "# TYPE payment_amqp_connected gauge\n"
                 "payment_amqp_connected %d\n"
                 "# HELP payment_otel_spans_total OTLP 导出的 span（exported / dropped）\n"
                 "# TYPE payment_otel_spans_total counter\n"
                 "payment_otel_spans_total{result=\"exported\"} %" PRIuFAST64
                 "\n"
                 "payment_otel_spans_total{result=\"dropped\"} %" PRIuFAST64 "\n",
                 atomic_load(&g_metrics.callbacks_total), atomic_load(&g_metrics.callbacks_bad_signature),
                 atomic_load(&g_metrics.callbacks_bad_request), atomic_load(&g_metrics.callbacks_duplicate),
                 atomic_load(&g_metrics.callbacks_db_error), atomic_load(&g_metrics.outbox_published),
                 atomic_load(&g_metrics.outbox_failed), atomic_load(&g_metrics.outbox_pending),
                 atomic_load(&g_metrics.amqp_connected) ? 1 : 0, atomic_load(&g_otel_exported),
                 atomic_load(&g_otel_dropped));
        return reply(c, MHD_HTTP_OK, "text/plain; version=0.0.4", buf);
}

static enum MHD_Result handle_callback(struct MHD_Connection* c, const struct request_body* rb,
                                       struct otel_span* span) {
        atomic_fetch_add(&g_metrics.callbacks_total, 1);
        if (rb->too_large) {
                atomic_fetch_add(&g_metrics.callbacks_bad_request, 1);
                return reply(c, MHD_HTTP_CONTENT_TOO_LARGE, "application/json", "{\"error\":\"body too large\"}");
        }
        const char* sig = MHD_lookup_connection_value(c, MHD_HEADER_KIND, "X-Signature");
        if (!verify_signature(rb->data ? rb->data : "", rb->len, sig)) {
                atomic_fetch_add(&g_metrics.callbacks_bad_signature, 1);
                log_json("WARN", "invalid signature", nullptr);
                return reply(c, MHD_HTTP_UNAUTHORIZED, "application/json", "{\"error\":\"invalid signature\"}");
        }

        json_error_t jerr;
        json_t* root            = json_loadb(rb->data, rb->len, 0, &jerr);
        const char* order_id    = json_string_value(json_object_get(root, "order_id"));
        const char* status      = json_string_value(json_object_get(root, "status"));
        const char* txn         = json_string_value(json_object_get(root, "provider_txn_id"));
        json_t* amount_j        = json_object_get(root, "amount_cents");
        const char* traceparent = MHD_lookup_connection_value(c, MHD_HEADER_KIND, "traceparent");
        if (root == nullptr || order_id == nullptr || txn == nullptr || !json_is_integer(amount_j) ||
            status == nullptr || (strcmp(status, "succeeded") != 0 && strcmp(status, "failed") != 0)) {
                json_decref(root);
                atomic_fetch_add(&g_metrics.callbacks_bad_request, 1);
                return reply(c, MHD_HTTP_BAD_REQUEST, "application/json",
                             "{\"error\":\"order_id, amount_cents(int), status(succeeded|failed), provider_txn_id "
                             "required\"}");
        }

        char amount[32];
        snprintf(amount, sizeof amount, "%" JSON_INTEGER_FORMAT, json_integer_value(amount_j));
        /* 写入 outbox 的 traceparent 用本服务 SERVER span（而不是上游原值），
         * 这样 order 消费 payment.succeeded 时的 span 挂在 payment-adapter 之下，链路完整 */
        (void)traceparent;
        char own_tp[56];
        otel_traceparent(span, own_tp);
        otel_span_attr_str(span, "payment.order_id", order_id);
        otel_span_attr_str(span, "payment.status", status);
        char headers[256];
        snprintf(headers, sizeof headers, "{\"traceparent\":\"%s\"}", own_tp); /* W3C Trace Context 传到事件 */
        char* raw             = strndup(rb->data, rb->len);
        const char* params[6] = {order_id, amount, status, txn, raw, headers};

        static const char sql[] =
                "SELECT payment_id::text, created FROM payment_svc.record_payment($1::uuid, $2::bigint, $3, $4, "
                "$5::jsonb, $6::jsonb)";
        PGconn* conn  = db();
        PGresult* res = PQexecParams(conn, sql, 6, nullptr, params, nullptr, nullptr, 0);
        /* 长连接可能已被对端关闭（数据库重启、网格 sidecar 重建、空闲超时）：PQstatus 只在下一次使用时才变为
         * CONNECTION_BAD。此时没有 SQLSTATE，语句也没有执行到服务器，重连后重试一次是安全的
         * （record_payment 以 provider_txn_id 幂等，即使上一次实际已提交也只会返回 created=false）。
         *   https://www.postgresql.org/docs/current/libpq-status.html#LIBPQ-PQSTATUS */
        if (PQresultStatus(res) != PGRES_TUPLES_OK && PQstatus(conn) == CONNECTION_BAD) {
                log_json("WARN", "postgres connection lost, reconnecting", "\"err\":\"%s\"", "connection bad");
                PQclear(res);
                conn = db();
                res  = PQexecParams(conn, sql, 6, nullptr, params, nullptr, nullptr, 0);
        }
        free(raw);

        enum MHD_Result ret;
        if (PQresultStatus(res) != PGRES_TUPLES_OK) {
                const char* state = PQresultErrorField(res, PG_DIAG_SQLSTATE);
                bool bad_input    = state != nullptr && (strcmp(state, "22P02") == 0 || strcmp(state, "23514") == 0);
                atomic_fetch_add(bad_input ? &g_metrics.callbacks_bad_request : &g_metrics.callbacks_db_error, 1);
                log_json("ERROR", "record_payment failed", "\"sqlstate\":\"%s\"", state ? state : "?");
                /* 5xx 让渠道稍后重试回调（渠道侧至少一次投递 + 我们的幂等 = 恰好一次生效） */
                ret = bad_input ? reply(c, MHD_HTTP_BAD_REQUEST, "application/json", "{\"error\":\"invalid input\"}")
                                : reply(c, MHD_HTTP_SERVICE_UNAVAILABLE, "application/json",
                                        "{\"error\":\"database unavailable\"}");
        } else {
                bool created = PQgetvalue(res, 0, 1)[0] == 't';
                if (!created) atomic_fetch_add(&g_metrics.callbacks_duplicate, 1);
                otel_span_attr_str(span, "payment.duplicate", created ? "false" : "true");
                log_json("INFO", "payment recorded",
                         "\"order_id\":\"%s\",\"payment_id\":\"%s\",\"status\":\"%s\",\"duplicate\":%s,"
                         "\"trace_id\":\"%s\",\"span_id\":\"%s\"",
                         order_id, PQgetvalue(res, 0, 0), status, created ? "false" : "true", span->trace_id,
                         span->span_id);
                ret = reply_json(c, MHD_HTTP_OK,
                                 json_pack("{s:s, s:b}", "payment_id", PQgetvalue(res, 0, 0), "duplicate", !created));
        }
        PQclear(res);
        json_decref(root);
        return ret;
}

/* libmicrohttpd 访问回调：同一请求会被调用多次（首次分配上下文、多次上传 body、最后一次处理） */
static enum MHD_Result on_request(void* cls, struct MHD_Connection* c, const char* url, const char* method,
                                  const char* version, const char* upload_data, size_t* upload_size, void** req_cls) {
        (void)cls;
        (void)version;
        if (*req_cls == nullptr) {
                struct request_body* rb = calloc(1, sizeof *rb);
                if (rb == nullptr) return MHD_NO;
                *req_cls = rb;
                return MHD_YES;
        }
        struct request_body* rb = *req_cls;
        if (*upload_size > 0) {
                if (rb->len + *upload_size > MAX_BODY) {
                        rb->too_large = true;
                } else {
                        char* p = realloc(rb->data, rb->len + *upload_size + 1);
                        if (p == nullptr) return MHD_NO;
                        memcpy(p + rb->len, upload_data, *upload_size);
                        rb->data = p;
                        rb->len += *upload_size;
                        rb->data[rb->len] = '\0';
                }
                *upload_size = 0;
                return MHD_YES;
        }

        if (strcmp(method, "GET") == 0 && strcmp(url, "/healthz") == 0) {
                return reply(c, MHD_HTTP_OK, "text/plain", "ok\n");
        }
        if (strcmp(method, "GET") == 0 && strcmp(url, "/readyz") == 0) {
                bool db_ok    = PQstatus(db()) == CONNECTION_OK;
                bool mq_ok    = atomic_load(&g_metrics.amqp_connected);
                bool stopping = atomic_load(&g_stopping);
                char body[128];
                snprintf(body, sizeof body, "{\"postgres\":\"%s\",\"rabbitmq\":\"%s\",\"shutdown\":%s}\n",
                         db_ok ? "ok" : "down", mq_ok ? "ok" : "down", stopping ? "true" : "false");
                return reply(c, (db_ok && mq_ok && !stopping) ? MHD_HTTP_OK : MHD_HTTP_SERVICE_UNAVAILABLE,
                             "application/json", body);
        }
        if (strcmp(method, "GET") == 0 && strcmp(url, "/metrics") == 0) return handle_metrics(c);
        if (strcmp(method, "POST") == 0 && strcmp(url, "/v1/payments/callback") == 0) {
                /* SERVER span：父为请求头 traceparent（BFF / 渠道模拟器带来），无则开启新 trace */
                struct otel_span span;
                otel_span_start(&span, MHD_lookup_connection_value(c, MHD_HEADER_KIND, "traceparent"),
                                "POST /v1/payments/callback", OTEL_KIND_SERVER);
                otel_span_attr_str(&span, "http.request.method", "POST");
                otel_span_attr_str(&span, "http.route", "/v1/payments/callback");
                tl_last_status    = 0;
                enum MHD_Result r = handle_callback(c, rb, &span);
                otel_span_attr_int(&span, "http.response.status_code", tl_last_status);
                if (tl_last_status >= 500)
                        otel_span_error(&span, "server error"); /* 4xx 不算服务端错误（OTel HTTP 语义约定） */
                otel_span_end(&span);
                return r;
        }
        return reply(c, MHD_HTTP_NOT_FOUND, "application/json", "{\"error\":\"not found\"}");
}

static void on_completed(void* cls, struct MHD_Connection* c, void** req_cls, enum MHD_RequestTerminationCode toe) {
        (void)cls;
        (void)c;
        (void)toe;
        struct request_body* rb = *req_cls;
        if (rb != nullptr) {
                free(rb->data);
                free(rb);
                *req_cls = nullptr;
        }
}

int main(void) {
        g_cfg = (struct config){
                .database_url =
                        env_or("DATABASE_URL",
                               "postgresql://payment_svc@postgres:5432/simple?application_name=payment-adapter"),
                .amqp_host         = env_or("AMQP_HOST", "rabbitmq"),
                .amqp_port         = atoi(env_or("AMQP_PORT", "5672")),
                .amqp_user         = env_or("AMQP_USER", "simple"),
                .amqp_pass         = env_or("AMQP_PASS", ""), /* 无默认密码：由 Secret / .env 注入 */
                .hmac_secret       = env_or("PAYMENT_HMAC_SECRET", ""),
                .http_port         = atoi(env_or("HTTP_PORT", "8080")),
                .relay_interval_ms = atoi(env_or("RELAY_INTERVAL_MS", "200")),
        };

        /* 回调验签密钥必须显式注入（scripts/gen-secrets.py 生成；K8S 中来自 Secret simple-secrets）。
         * 不提供默认值：空密钥会让任何人都能伪造“支付成功”回调，宁可启动失败（fail fast）。 */
        if (g_cfg.hmac_secret[0] == '\0') {
                log_json("ERROR", "PAYMENT_HMAC_SECRET is required", nullptr);
                return 1;
        }

        /* 屏蔽信号，由主线程 sigwait 同步处理（避免在异步信号处理函数中做复杂操作） */
        sigset_t set;
        sigemptyset(&set);
        sigaddset(&set, SIGTERM);
        sigaddset(&set, SIGINT);
        pthread_sigmask(SIG_BLOCK, &set, nullptr);
        signal(SIGPIPE, SIG_IGN);

        otel_init("payment-adapter");

        pthread_t relay;
        if (pthread_create(&relay, nullptr, relay_main, nullptr) != 0) {
                log_json("ERROR", "failed to start relay thread", nullptr);
                return 1;
        }

        struct MHD_Daemon* d =
                MHD_start_daemon(MHD_USE_INTERNAL_POLLING_THREAD | MHD_USE_ERROR_LOG | MHD_ALLOW_SUSPEND_RESUME,
                                 (uint16_t)g_cfg.http_port, nullptr, nullptr, &on_request, nullptr,
                                 MHD_OPTION_THREAD_POOL_SIZE, (unsigned int)4, MHD_OPTION_CONNECTION_TIMEOUT,
                                 (unsigned int)15, MHD_OPTION_NOTIFY_COMPLETED, &on_completed, nullptr, MHD_OPTION_END);
        if (d == nullptr) {
                log_json("ERROR", "failed to start http server", "\"port\":%d", g_cfg.http_port);
                return 1;
        }
        log_json("INFO", "http listening", "\"port\":%d", g_cfg.http_port);

        int sig = 0;
        sigwait(&set, &sig);
        log_json("INFO", "shutdown signal received", "\"signal\":%d", sig);

        /* 优雅停机：/readyz 先返回 503，等待 2s 摘流量；再停止 HTTP（等待在途请求）；最后停 relay */
        atomic_store(&g_stopping, true);
        struct timespec drain = {.tv_sec = 2};
        nanosleep(&drain, nullptr);
        MHD_stop_daemon(d);
        pthread_join(relay, nullptr);
        otel_shutdown(); /* flush 剩余 span */
        log_json("INFO", "shutdown complete", nullptr);
        return 0;
}
