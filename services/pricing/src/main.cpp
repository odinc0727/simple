// =============================================================================
// pricing —— 计价服务（C++26 + Apache bRPC）
// =============================================================================
// 调用关系：
//   order(Go, gRPC 客户端) ──h2/gRPC──▶ pricing ──baidu_std──▶ promotion
//
// 一个 bRPC 端口同时接受 baidu_std、HTTP/1.1(JSON)、h2/gRPC 请求，协议由服务端自动识别：
//   https://github.com/apache/brpc/blob/master/docs/cn/server.md
//   https://github.com/apache/brpc/blob/master/docs/en/http_derivatives.md
// 因此 Go 的 google.golang.org/grpc 客户端可以直接调用本服务，路径为
//   /simple.pricing.v1.PricingService/Quote
// 也可以用 curl 调试（HTTP+JSON 自动映射到 protobuf）：
//   body='{"customer_id":"x","items":[{"product_id":"p","quantity":2,"unit_price_cents":39900}]}'
//   curl -s localhost:8001/simple.pricing.v1.PricingService/Quote -d "$body"
//   （不用反斜杠续行：// 注释行尾的反斜杠会把下一行并入注释，GCC 报 -Wcomment "multi-line comment"）
//
// 治理（应用层）：
//   - 超时：调用 promotion 的 timeout_ms（默认 100ms），超时即降级
//   - 重试：max_retry=1（Apply 是纯计算、幂等，可以安全重试）
//   - 熔断：ChannelOptions.enable_circuit_breaker，bRPC 按错误率自动隔离故障节点
//           https://github.com/apache/brpc/blob/master/docs/cn/circuit_breaker.md
//   - 降级：promotion 失败时按“无优惠”返回，并置 promotion_degraded=true，主流程不受影响
//   - 自我保护：ServerOptions.max_concurrency 超限返回 ELIMIT
//           https://github.com/apache/brpc/blob/master/docs/cn/server.md#限制最大并发
// 可观测性：/health /status /vars /brpc_metrics /threads /bthreads /flags（见 promotion/src/main.cpp 注释）
// =============================================================================
#include <brpc/channel.h>
#include <brpc/server.h>
#include <butil/logging.h>
#include <bvar/bvar.h>
#include <gflags/gflags.h>

#include <cstdint>
#include <format>
#include <limits>
#include <ranges>
#include <string>

#include "simple/pricing/v1/pricing.pb.h"
#include "simple/promotion/v1/promotion.pb.h"
#include "simple_otel.h"  // OpenTelemetry SERVER/CLIENT span（platform/cpp/simple_otel）

DEFINE_int32(port, 8001, "监听端口（baidu_std / HTTP / h2-gRPC 共用）");
DEFINE_string(promotion_addr, "promotion:8002", "promotion 服务地址，支持 bRPC naming service 写法，如 list://a:1,b:2");
DEFINE_string(promotion_lb, "", "负载均衡算法（单地址留空；多地址可用 rr / la / c_murmurhash）");
DEFINE_int32(promotion_timeout_ms, 100, "调用 promotion 的超时（毫秒）");
DEFINE_int32(promotion_max_retry, 1, "调用 promotion 的最大重试次数");
DEFINE_int32(max_concurrency, 4000, "服务端最大并发");

namespace {

namespace pricing = simple::pricing::v1;
namespace promo   = simple::promotion::v1;

bvar::Adder<int64_t> g_quotes("pricing_quotes_total");
bvar::Adder<int64_t> g_degraded("pricing_promotion_degraded_total");
// 调用 promotion 的客户端延迟（自动导出 qps / 分位数 / 最大值）
bvar::LatencyRecorder g_promotion_latency("pricing_promotion_call");

class PricingServiceImpl final : public pricing::PricingService {
public:
        explicit PricingServiceImpl(brpc::Channel* promotion) : promotion_stub_(promotion) {}

        void Quote(google::protobuf::RpcController* cntl_base, const pricing::QuoteRequest* req,
                   pricing::QuoteResponse* resp, google::protobuf::Closure* done) override {
                brpc::ClosureGuard done_guard(done);
                auto* cntl = static_cast<brpc::Controller*>(cntl_base);
                simple_otel::ServerSpan span(cntl);  // 先于 done_guard 析构：span 结束后才发送响应
                g_quotes << 1;

                if (req->items_size() == 0) {
                        cntl->SetFailed(brpc::EREQUEST, "items must not be empty");
                        return;
                }

                // C++20 ranges 校验 + 求和；用 __int128 中间值防止溢出后再检查范围
                __int128 subtotal = 0;
                int64_t quantity  = 0;
                for (const auto& item : req->items()) {
                        if (item.quantity() <= 0 || item.unit_price_cents() <= 0) {
                                cntl->SetFailed(brpc::EREQUEST, "invalid item %s", item.product_id().c_str());
                                return;
                        }
                        subtotal += static_cast<__int128>(item.unit_price_cents()) * item.quantity();
                        quantity += item.quantity();
                }
                if (subtotal > std::numeric_limits<int64_t>::max()) {
                        cntl->SetFailed(brpc::EREQUEST, "subtotal overflow");
                        return;
                }
                resp->set_subtotal_cents(static_cast<int64_t>(subtotal));

                // ---- 调用 promotion（同步调用：只挂起当前 bthread）----
                promo::ApplyRequest preq;
                preq.set_customer_id(req->customer_id());
                preq.set_subtotal_cents(resp->subtotal_cents());
                preq.set_total_quantity(static_cast<int32_t>(quantity));
                promo::ApplyResponse presp;
                brpc::Controller pcntl;
                pcntl.set_log_id(cntl->log_id());  // 透传 log_id，便于跨服务串联日志
                {
                        // CLIENT span，并经 baidu_std user fields 把 traceparent 传给 promotion
                        simple_otel::ClientSpan cspan(span, "simple.promotion.v1.PromotionService/Apply", &pcntl);
                        promotion_stub_.Apply(&pcntl, &preq, &presp, nullptr);
                }
                g_promotion_latency << pcntl.latency_us();

                int64_t discount = 0;
                if (pcntl.Failed()) {
                        // 降级：促销不可用时按原价，不影响下单主流程
                        g_degraded << 1;
                        resp->set_promotion_degraded(true);
                        LOG(WARNING) << std::format("promotion degraded: code={} text={} trace_id={}",
                                                    pcntl.ErrorCode(), pcntl.ErrorText(), span.trace_id());
                } else {
                        discount = std::min(presp.discount_cents(), resp->subtotal_cents());
                        for (const auto& rule : presp.applied_rules()) resp->add_applied_rules(rule);
                }
                resp->set_discount_cents(discount);
                resp->set_total_cents(resp->subtotal_cents() - discount);
        }

private:
        promo::PromotionService_Stub promotion_stub_;
};

}  // namespace

int main(int argc, char* argv[]) {
        gflags::ParseCommandLineFlags(&argc, &argv, true);
        simple_otel::Init("pricing");

        // ---- 下游 promotion 的 Channel：baidu_std 协议 + 超时 + 重试 + 熔断 ----
        brpc::ChannelOptions copts;
        copts.protocol               = brpc::PROTOCOL_BAIDU_STD;
        copts.connection_type        = "single";  // baidu_std 支持单连接多路复用
        copts.timeout_ms             = FLAGS_promotion_timeout_ms;
        copts.connect_timeout_ms     = 50;
        copts.max_retry              = FLAGS_promotion_max_retry;
        copts.enable_circuit_breaker = true;  // 按错误率熔断
        brpc::Channel promotion;
        if (promotion.Init(FLAGS_promotion_addr.c_str(), FLAGS_promotion_lb.c_str(), &copts) != 0) {
                LOG(ERROR) << "failed to init channel to promotion at " << FLAGS_promotion_addr;
                return 1;
        }

        brpc::Server server;
        PricingServiceImpl service(&promotion);
        if (server.AddService(&service, brpc::SERVER_DOESNT_OWN_SERVICE) != 0) {
                LOG(ERROR) << "failed to add PricingService";
                return 1;
        }
        brpc::ServerOptions options;
        options.max_concurrency = FLAGS_max_concurrency;
        if (server.Start(FLAGS_port, &options) != 0) {
                LOG(ERROR) << "failed to start pricing server on port " << FLAGS_port;
                return 1;
        }
        LOG(INFO) << std::format("pricing listening on :{}, promotion={}", FLAGS_port, FLAGS_promotion_addr);
        server.RunUntilAskedToQuit();
        simple_otel::Shutdown();  // flush 剩余 span
        return 0;
}
