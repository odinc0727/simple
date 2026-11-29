// =============================================================================
// simple_otel —— C++ bRPC 服务共用的 OpenTelemetry 链路追踪封装
// =============================================================================
// 提供：
//   simple_otel::Init("pricing")    进程启动时初始化 TracerProvider（OTLP/HTTP protobuf → Collector :4318）
//   simple_otel::Shutdown()         退出前 flush 未导出的 span
//   simple_otel::ServerSpan span(cntl);       在 RPC 处理函数开头创建 SERVER span，析构时结束，
//                                             cntl->Failed() 时标记错误
//   simple_otel::ClientSpan c(span, "simple.promotion.v1.PromotionService/Apply", &pcntl);
//                                             下游调用的 CLIENT span，并把 traceparent 注入 pcntl
//
// 传播（W3C Trace Context，https://www.w3.org/TR/trace-context/）：
//   - h2/gRPC、HTTP 请求：从 HTTP 头 traceparent / tracestate 提取（Go/Node 的 gRPC 客户端埋点会写入）
//   - baidu_std 请求：没有 HTTP 头，使用 bRPC 的 RPC meta user fields 携带同名键
//     （Controller::request_user_fields()，https://github.com/apache/brpc/blob/master/src/brpc/controller.h ）
//
// 为什么不用 RuntimeContext / Scope（线程局部的“当前 span”）：
//   bRPC 的处理函数运行在 bthread（M:N 协程）上，同步 RPC 会挂起当前 bthread，恢复时可能在另一个
//   pthread 上；基于 thread_local 的上下文会串到别的请求。因此这里一律显式传递父 SpanContext
//   （StartSpanOptions.parent），不依赖线程局部状态。
//   bthread 说明：https://github.com/apache/brpc/blob/master/docs/cn/bthread.md
//
// 环境变量（OTel 规范，https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/ ）：
//   OTEL_SDK_DISABLED=true                 关闭（返回 no-op tracer）
//   OTEL_EXPORTER_OTLP_ENDPOINT            默认 http://otel-collector:4318（自动追加 /v1/traces）
//   OTEL_EXPORTER_OTLP_TRACES_ENDPOINT     完整 URL，优先级更高
// 语义约定（RPC span）：https://opentelemetry.io/docs/specs/semconv/rpc/rpc-spans/
// =============================================================================
#pragma once

#include <brpc/controller.h>
#include <opentelemetry/nostd/shared_ptr.h>
#include <opentelemetry/trace/span.h>
#include <opentelemetry/trace/span_context.h>

#include <string>
#include <string_view>

namespace simple_otel {

void Init(std::string_view service_name);
void Shutdown();
bool Enabled();

// 当前 span 的 trace_id（32 位十六进制）；无效时返回空串。用于把 trace_id 写进日志。
std::string TraceIdHex(const opentelemetry::trace::SpanContext& ctx);

class ServerSpan {
public:
        explicit ServerSpan(brpc::Controller* cntl);
        ~ServerSpan();
        ServerSpan(const ServerSpan&)            = delete;
        ServerSpan& operator=(const ServerSpan&) = delete;

        opentelemetry::trace::Span& span() {
                return *span_;
        }
        opentelemetry::trace::SpanContext context() const {
                return span_->GetContext();
        }
        std::string trace_id() const {
                return TraceIdHex(context());
        }

private:
        brpc::Controller* cntl_;
        opentelemetry::nostd::shared_ptr<opentelemetry::trace::Span> span_;
};

class ClientSpan {
public:
        // name 形如 "simple.promotion.v1.PromotionService/Apply"；out 为下游调用的 Controller（注入 traceparent）
        ClientSpan(const ServerSpan& parent, std::string_view name, brpc::Controller* out);
        ~ClientSpan();
        ClientSpan(const ClientSpan&)            = delete;
        ClientSpan& operator=(const ClientSpan&) = delete;

private:
        brpc::Controller* out_;
        opentelemetry::nostd::shared_ptr<opentelemetry::trace::Span> span_;
};

}  // namespace simple_otel
