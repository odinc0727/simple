/*
 * otel.h —— payment-adapter（C23）的最小 OpenTelemetry 链路实现
 *
 * 没有官方 C SDK（OpenTelemetry 只提供 C++ SDK：https://opentelemetry.io/docs/languages/ ），
 * 这里按规范手工实现最小子集：
 *   - W3C Trace Context：解析/生成 traceparent（https://www.w3.org/TR/trace-context/ ）
 *   - span 模型：trace_id / span_id / parent_span_id / kind / 起止时间 / 属性 / 状态
 *   - OTLP/HTTP JSON 导出：POST {endpoint}/v1/traces，Content-Type: application/json
 *       https://opentelemetry.io/docs/specs/otlp/#otlphttp
 *       JSON 映射（trace_id/span_id 用十六进制字符串、枚举用整数、uint64 用字符串）：
 *       https://opentelemetry.io/docs/specs/otlp/#json-protobuf-encoding
 *   - 后台导出线程：有界队列 + 每秒批量发送（libcurl），队列满时丢弃并计数，绝不阻塞请求线程
 * 环境变量：OTEL_SDK_DISABLED=true 关闭；OTEL_EXPORTER_OTLP_TRACES_ENDPOINT（完整 URL，
 *   默认 http://otel-collector:4318/v1/traces）
 */
#ifndef PAYMENT_ADAPTER_OTEL_H
#define PAYMENT_ADAPTER_OTEL_H

#include <stdatomic.h>
#include <stdint.h>

enum otel_kind { OTEL_KIND_INTERNAL = 1, OTEL_KIND_SERVER = 2, OTEL_KIND_CLIENT = 3, OTEL_KIND_PRODUCER = 4 };

struct otel_span {
    char     trace_id[33];
    char     span_id[17];
    char     parent_span_id[17];   /* 空串表示根 span */
    char     name[96];
    int      kind;
    uint64_t start_ns;
    uint64_t end_ns;
    int      status;               /* 0 未设置 / 1 OK / 2 ERROR */
    char     status_msg[96];
    char     attrs[512];           /* 预先编码的 OTLP JSON 属性数组元素，逗号分隔，可为空 */
    int      sampled;
};

extern atomic_uint_fast64_t g_otel_exported;   /* 导出成功的 span 数 */
extern atomic_uint_fast64_t g_otel_dropped;    /* 队列满 / 导出失败丢弃的 span 数 */

void otel_init(const char *service_name);
void otel_shutdown(void);          /* flush 剩余 span，停止导出线程 */

/* 以 traceparent（可为 nullptr / 非法）为父，开始一个 span；父无效时开启新 trace */
void otel_span_start(struct otel_span *s, const char *parent_traceparent, const char *name, int kind);
/* 追加字符串 / 整数属性（值会做 JSON 转义） */
void otel_span_attr_str(struct otel_span *s, const char *key, const char *val);
void otel_span_attr_int(struct otel_span *s, const char *key, long long val);
void otel_span_error(struct otel_span *s, const char *msg);
/* 结束并入队导出 */
void otel_span_end(struct otel_span *s);
/* 本 span 的 traceparent（下游以它为父），out 至少 56 字节 */
void otel_traceparent(const struct otel_span *s, char out[static 56]);
/* 从 traceparent 取 trace-id（校验格式），失败返回 false */
[[nodiscard]] bool otel_trace_id_of(const char *tp, char out[static 33]);

#endif
