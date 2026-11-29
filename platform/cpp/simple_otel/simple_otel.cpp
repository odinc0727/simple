// simple_otel 实现，说明见 simple_otel.h
#include "simple_otel.h"

#include <brpc/http_header.h>
#include <google/protobuf/descriptor.h>
#include <opentelemetry/context/context.h>
#include <opentelemetry/exporters/otlp/otlp_http_exporter_factory.h>
#include <opentelemetry/exporters/otlp/otlp_http_exporter_options.h>
#include <opentelemetry/sdk/resource/resource.h>
#include <opentelemetry/sdk/trace/batch_span_processor_factory.h>
#include <opentelemetry/sdk/trace/batch_span_processor_options.h>
#include <opentelemetry/sdk/trace/samplers/always_on_factory.h>
#include <opentelemetry/sdk/trace/samplers/parent_factory.h>
#include <opentelemetry/sdk/trace/tracer_provider.h>
#include <opentelemetry/sdk/trace/tracer_provider_factory.h>
#include <opentelemetry/trace/context.h>
#include <opentelemetry/trace/noop.h>
#include <opentelemetry/trace/propagation/http_trace_context.h>
#include <opentelemetry/trace/provider.h>

#include <cstdlib>
#include <memory>
#include <string>
#include <utility>

namespace simple_otel {
namespace {

namespace trace_api = opentelemetry::trace;
namespace trace_sdk = opentelemetry::sdk::trace;
namespace otlp      = opentelemetry::exporter::otlp;
namespace nostd     = opentelemetry::nostd;
namespace ctx       = opentelemetry::context;

bool g_enabled = false;
std::shared_ptr<trace_sdk::TracerProvider> g_provider;
nostd::shared_ptr<trace_api::Tracer> g_tracer;

std::string Env(const char* k, std::string def) {
        const char* v = std::getenv(k);
        return (v && *v) ? std::string(v) : std::move(def);
}

// ---- 载体：从 bRPC 请求读取 / 向 bRPC 请求写入 traceparent ----
// 服务端：HTTP 头（h2/gRPC/HTTP）优先，其次 baidu_std 的 user fields
class ServerCarrier final : public ctx::propagation::TextMapCarrier {
public:
        explicit ServerCarrier(brpc::Controller* c) : c_(c) {}
        nostd::string_view Get(nostd::string_view key) const noexcept override {
                const std::string k(key.data(), key.size());
                if (const std::string* v = c_->http_request().GetHeader(k)) return {v->data(), v->size()};
                if (c_->has_request_user_fields()) {
                        auto* m = c_->request_user_fields();
                        if (auto* v = m->seek(k)) return {v->data(), v->size()};
                }
                return {};
        }
        void Set(nostd::string_view, nostd::string_view) noexcept override {}

private:
        brpc::Controller* c_;
};

// 客户端：同时写 user fields（baidu_std）与 HTTP 头（h2/HTTP），由协议决定实际使用哪一个
class ClientCarrier final : public ctx::propagation::TextMapCarrier {
public:
        explicit ClientCarrier(brpc::Controller* c) : c_(c) {}
        nostd::string_view Get(nostd::string_view) const noexcept override {
                return {};
        }
        void Set(nostd::string_view key, nostd::string_view value) noexcept override {
                const std::string k(key.data(), key.size()), v(value.data(), value.size());
                (*c_->request_user_fields())[k] = v;
                c_->http_request().SetHeader(k, v);
        }

private:
        brpc::Controller* c_;
};

trace_api::propagation::HttpTraceContext& Propagator() {
        static trace_api::propagation::HttpTraceContext p;
        return p;
}

std::string RpcName(brpc::Controller* c) {
        // OTel RPC 语义约定的 span 名：$package.$service/$method
        if (auto* m = c->method()) return m->service()->full_name() + "/" + m->name();
        return "rpc";
}

}  // namespace

bool Enabled() {
        return g_enabled;
}

void Init(std::string_view service_name) {
        if (Env("OTEL_SDK_DISABLED", "false") == "true") {
                g_tracer = trace_api::Provider::GetTracerProvider()->GetTracer("simple");  // 默认 no-op
                return;
        }
        otlp::OtlpHttpExporterOptions eo;
        eo.url          = Env("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT",
                              Env("OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4318") + "/v1/traces");
        eo.content_type = otlp::HttpRequestContentType::kBinary;  // protobuf 编码
        eo.timeout      = std::chrono::seconds(3);
        auto exporter   = otlp::OtlpHttpExporterFactory::Create(eo);

        trace_sdk::BatchSpanProcessorOptions bo;
        bo.max_queue_size        = 8192;
        bo.schedule_delay_millis = std::chrono::milliseconds(1000);
        bo.max_export_batch_size = 512;
        auto processor           = trace_sdk::BatchSpanProcessorFactory::Create(std::move(exporter), bo);

        auto resource = opentelemetry::sdk::resource::Resource::Create({
                {"service.name", std::string(service_name)},
                {"service.namespace", "simple"},
                {"telemetry.sdk.language", "cpp"},
        });
        // 尊重上游采样决定：父 span 采样则采样，根 span 一律采样
        auto sampler = trace_sdk::ParentBasedSamplerFactory::Create(trace_sdk::AlwaysOnSamplerFactory::Create());
        std::unique_ptr<trace_sdk::TracerProvider> provider =
                trace_sdk::TracerProviderFactory::Create(std::move(processor), resource, std::move(sampler));
        g_provider = std::shared_ptr<trace_sdk::TracerProvider>(std::move(provider));
        g_tracer   = g_provider->GetTracer("simple.brpc", "1.0.0");
        g_enabled  = true;
}

void Shutdown() {
        if (g_provider) {
                g_provider->ForceFlush(std::chrono::milliseconds(3000));
                g_provider->Shutdown();
        }
}

std::string TraceIdHex(const trace_api::SpanContext& sc) {
        if (!sc.IsValid()) return {};
        char buf[32];
        sc.trace_id().ToLowerBase16(buf);
        return std::string(buf, sizeof(buf));
}

ServerSpan::ServerSpan(brpc::Controller* cntl) : cntl_(cntl) {
        if (!g_tracer) g_tracer = trace_api::Provider::GetTracerProvider()->GetTracer("simple");
        ServerCarrier carrier(cntl);
        ctx::Context empty;
        auto extracted = Propagator().Extract(carrier, empty);
        auto parent    = trace_api::GetSpan(extracted)->GetContext();

        trace_api::StartSpanOptions so;
        so.kind = trace_api::SpanKind::kServer;
        if (parent.IsValid()) so.parent = parent;
        const std::string name = RpcName(cntl);
        span_                  = g_tracer->StartSpan(
                name,
                {
                        {"rpc.system", "brpc"},
                        {"rpc.method", cntl->method() ? cntl->method()->name() : std::string()},
                        {"rpc.service", cntl->method() ? cntl->method()->service()->full_name() : std::string()},
                        {"network.protocol.name", cntl->request_protocol() == brpc::PROTOCOL_BAIDU_STD ? "baidu_std"
                                                  : cntl->request_protocol() == brpc::PROTOCOL_H2      ? "h2"
                                                                                                       : "http"},
                        {"client.address", butil::endpoint2str(cntl->remote_side()).c_str()},
                },
                so);
}

ServerSpan::~ServerSpan() {
        if (cntl_->Failed()) {
                span_->SetAttribute("rpc.brpc.error_code", cntl_->ErrorCode());
                span_->SetStatus(trace_api::StatusCode::kError, cntl_->ErrorText());
        }
        span_->End();
}

ClientSpan::ClientSpan(const ServerSpan& parent, std::string_view name, brpc::Controller* out) : out_(out) {
        trace_api::StartSpanOptions so;
        so.kind   = trace_api::SpanKind::kClient;
        so.parent = parent.context();
        span_     = g_tracer->StartSpan(std::string(name), {{"rpc.system", "brpc"}}, so);
        // 把 CLIENT span 作为下游的父 span 注入
        ctx::Context c;
        c = trace_api::SetSpan(c, span_);
        ClientCarrier carrier(out);
        Propagator().Inject(carrier, c);
}

ClientSpan::~ClientSpan() {
        if (out_->Failed()) {
                span_->SetAttribute("rpc.brpc.error_code", out_->ErrorCode());
                span_->SetStatus(trace_api::StatusCode::kError, out_->ErrorText());
        }
        span_->End();
}

}  // namespace simple_otel
