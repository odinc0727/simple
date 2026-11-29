/* otel.c —— 见 otel.h */
#include "otel.h"

#include <curl/curl.h>
#include <jansson.h>
#include <openssl/rand.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "common.h"

atomic_uint_fast64_t g_otel_exported;
atomic_uint_fast64_t g_otel_dropped;

constexpr int QUEUE_CAP = 4096; /* 有界队列：内存上限约 4096 × sizeof(span) ≈ 4 MiB */
constexpr int BATCH_MAX = 512;

static struct {
        bool enabled;
        char service[64];
        char url[256];
        pthread_mutex_t mu;
        pthread_cond_t cv;
        struct otel_span* q;
        int head, len;
        bool stop;
        pthread_t thread;
} g = {.mu = PTHREAD_MUTEX_INITIALIZER, .cv = PTHREAD_COND_INITIALIZER};

static uint64_t now_ns(void) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        return (uint64_t)ts.tv_sec * 1'000'000'000ull + (uint64_t)ts.tv_nsec;
}

static void rand_hex(char* out, int bytes) {
        unsigned char b[16];
        if (RAND_bytes(b, bytes) != 1) { /* OpenSSL CSPRNG；失败时退化为时间种子 */
                uint64_t t = now_ns();
                for (int i = 0; i < bytes; i++) b[i] = (unsigned char)(t >> (i % 8 * 8)) ^ (unsigned char)i;
        }
        static const char hx[] = "0123456789abcdef";
        for (int i = 0; i < bytes; i++) {
                out[2 * i]     = hx[b[i] >> 4];
                out[2 * i + 1] = hx[b[i] & 15];
        }
        out[2 * bytes] = '\0';
}

static bool is_hex(const char* p, int n) {
        for (int i = 0; i < n; i++) {
                char ch = p[i];
                if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) return false;
        }
        return true;
}

bool otel_trace_id_of(const char* tp, char out[static 33]) {
        if (tp == nullptr || strlen(tp) != 55 || tp[2] != '-' || tp[35] != '-' || tp[52] != '-') return false;
        if (!is_hex(tp + 3, 32) || !is_hex(tp + 36, 16) || !is_hex(tp + 53, 2)) return false;
        memcpy(out, tp + 3, 32);
        out[32] = '\0';
        return strcmp(out, "00000000000000000000000000000000") != 0;
}

void otel_span_start(struct otel_span* s, const char* tp, const char* name, int kind) {
        memset(s, 0, sizeof *s);
        s->kind    = kind;
        s->sampled = 1;
        snprintf(s->name, sizeof s->name, "%s", name);
        if (otel_trace_id_of(tp, s->trace_id)) {
                memcpy(s->parent_span_id, tp + 36, 16);
                s->parent_span_id[16] = '\0';
                s->sampled            = (tp[54] - '0') & 1; /* flags 最低位 = sampled */
        } else {
                rand_hex(s->trace_id, 16);
        }
        rand_hex(s->span_id, 8);
        s->start_ns = now_ns();
}

static void attr_append(struct otel_span* s, const char* encoded) {
        size_t used = strlen(s->attrs);
        if (used + strlen(encoded) + 2 >= sizeof s->attrs) return; /* 超长丢弃该属性 */
        if (used) strcat(s->attrs, ",");
        strcat(s->attrs, encoded);
}

void otel_span_attr_str(struct otel_span* s, const char* key, const char* val) {
        json_t* o = json_pack("{s:s, s:{s:s}}", "key", key, "value", "stringValue", val ? val : "");
        char* txt = json_dumps(o, JSON_COMPACT);
        if (txt) attr_append(s, txt);
        free(txt);
        json_decref(o);
}

void otel_span_attr_int(struct otel_span* s, const char* key, long long val) {
        char buf[160];
        /* OTLP JSON 中 int64 以字符串表示 */
        snprintf(buf, sizeof buf, "{\"key\":\"%s\",\"value\":{\"intValue\":\"%lld\"}}", key, val);
        attr_append(s, buf);
}

void otel_span_error(struct otel_span* s, const char* msg) {
        s->status = 2;
        snprintf(s->status_msg, sizeof s->status_msg, "%s", msg);
}

void otel_traceparent(const struct otel_span* s, char out[static 56]) {
        snprintf(out, 56, "00-%s-%s-%02x", s->trace_id, s->span_id, s->sampled ? 1 : 0);
}

void otel_span_end(struct otel_span* s) {
        s->end_ns = now_ns();
        if (!g.enabled || !s->sampled) return;
        pthread_mutex_lock(&g.mu);
        if (g.len >= QUEUE_CAP) {
                atomic_fetch_add(&g_otel_dropped, 1);
        } else {
                g.q[(g.head + g.len) % QUEUE_CAP] = *s;
                g.len++;
                if (g.len >= BATCH_MAX) pthread_cond_signal(&g.cv);
        }
        pthread_mutex_unlock(&g.mu);
}

/* 把一批 span 编码为 OTLP JSON（ExportTraceServiceRequest） */
static char* encode(const struct otel_span* b, int n) {
        json_t* spans = json_array();
        for (int i = 0; i < n; i++) {
                char start[24], end[24], attrs[600];
                snprintf(start, sizeof start, "%llu", (unsigned long long)b[i].start_ns);
                snprintf(end, sizeof end, "%llu", (unsigned long long)b[i].end_ns);
                snprintf(attrs, sizeof attrs, "[%s]", b[i].attrs);
                json_t* attr_arr = json_loads(attrs, 0, nullptr);
                if (attr_arr == nullptr) attr_arr = json_array();
                json_t* sp = json_pack("{s:s, s:s, s:s, s:i, s:s, s:s, s:o, s:{s:i, s:s}}", "traceId", b[i].trace_id,
                                       "spanId", b[i].span_id, "name", b[i].name, "kind", b[i].kind,
                                       "startTimeUnixNano", start, "endTimeUnixNano", end, "attributes", attr_arr,
                                       "status", "code", b[i].status, "message", b[i].status_msg);
                if (b[i].parent_span_id[0]) json_object_set_new(sp, "parentSpanId", json_string(b[i].parent_span_id));
                json_array_append_new(spans, sp);
        }
        json_t* req =
                json_pack("{s:[{s:{s:[{s:s, s:{s:s}}, {s:s, s:{s:s}}, {s:s, s:{s:s}}]}, s:[{s:{s:s, s:s}, s:o}]}]}",
                          "resourceSpans", "resource", "attributes", "key", "service.name", "value", "stringValue",
                          g.service, "key", "service.namespace", "value", "stringValue", "simple", "key",
                          "telemetry.sdk.language", "value", "stringValue", "c", "scopeSpans", "scope", "name",
                          "simple.payment-adapter", "version", "1.0.0", "spans", spans);
        char* txt = json_dumps(req, JSON_COMPACT);
        json_decref(req);
        return txt;
}

static size_t discard(char* p, size_t sz, size_t n, void* ud) {
        (void)p;
        (void)ud;
        return sz * n;
}

static void export_batch(CURL* curl, const struct otel_span* b, int n) {
        char* body = encode(b, n);
        if (body == nullptr) {
                atomic_fetch_add(&g_otel_dropped, (uint_fast64_t)n);
                return;
        }
        struct curl_slist* h = curl_slist_append(nullptr, "Content-Type: application/json");
        curl_easy_setopt(curl, CURLOPT_URL, g.url);
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, h);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 3000L);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, discard);
        CURLcode rc = curl_easy_perform(curl);
        long code   = 0;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &code);
        if (rc == CURLE_OK && code >= 200 && code < 300) {
                atomic_fetch_add(&g_otel_exported, (uint_fast64_t)n);
        } else {
                atomic_fetch_add(&g_otel_dropped, (uint_fast64_t)n);
                log_json("WARN", "otlp export failed", "\"curl\":%d,\"http\":%ld,\"spans\":%d", (int)rc, code, n);
        }
        curl_slist_free_all(h);
        free(body);
}

static void* exporter_main(void* arg) {
        (void)arg;
        CURL* curl = curl_easy_init();
        static struct otel_span batch[BATCH_MAX];
        for (;;) {
                pthread_mutex_lock(&g.mu);
                if (g.len < BATCH_MAX && !g.stop) {
                        struct timespec until;
                        clock_gettime(CLOCK_REALTIME, &until);
                        until.tv_sec += 1; /* 最多攒 1s */
                        pthread_cond_timedwait(&g.cv, &g.mu, &until);
                }
                int n = g.len < BATCH_MAX ? g.len : BATCH_MAX;
                for (int i = 0; i < n; i++) batch[i] = g.q[(g.head + i) % QUEUE_CAP];
                g.head = (g.head + n) % QUEUE_CAP;
                g.len -= n;
                bool stop = g.stop && g.len == 0;
                pthread_mutex_unlock(&g.mu);
                if (n > 0 && curl != nullptr) export_batch(curl, batch, n);
                if (stop) break;
        }
        if (curl) curl_easy_cleanup(curl);
        return nullptr;
}

void otel_init(const char* service_name) {
        const char* disabled = getenv("OTEL_SDK_DISABLED");
        if (disabled != nullptr && strcmp(disabled, "true") == 0) return;
        snprintf(g.service, sizeof g.service, "%s", service_name);
        snprintf(g.url, sizeof g.url, "%s",
                 env_or("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "http://otel-collector:4318/v1/traces"));
        g.q = calloc(QUEUE_CAP, sizeof *g.q);
        if (g.q == nullptr) return;
        curl_global_init(CURL_GLOBAL_DEFAULT);
        if (pthread_create(&g.thread, nullptr, exporter_main, nullptr) != 0) return;
        g.enabled = true;
        log_json("INFO", "otel tracing enabled", "\"endpoint\":\"%s\"", g.url);
}

void otel_shutdown(void) {
        if (!g.enabled) return;
        pthread_mutex_lock(&g.mu);
        g.stop = true;
        pthread_cond_signal(&g.cv);
        pthread_mutex_unlock(&g.mu);
        pthread_join(g.thread, nullptr);
        g.enabled = false;
}
