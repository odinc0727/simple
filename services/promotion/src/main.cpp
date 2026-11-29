// =============================================================================
// promotion —— 促销规则服务（C++26 + Apache bRPC，baidu_std 协议）
// =============================================================================
// 职责：根据订单原价与件数计算优惠。只被 pricing 服务通过 bRPC 原生协议调用。
//
// 规则（演示用，硬编码在 kRules 中）：
//   FULL_500_MINUS_50  满 500 元减 50 元
//   VIP_5_OFF          VIP 客户再打 95 折（演示中以 customer_id 前缀判断，真实场景应查询客户等级）
//   BULK_3_PLUS        单笔 >= 3 件减 10 元
//
// 可观测性 / 可用性（全部是 bRPC 内置能力，与业务端口同端口）：
//   GET /health                 健康检查（compose / K8S 探针使用）
//   GET /status                 各方法 QPS、延迟、并发
//   GET /vars                   所有 bvar 指标；/brpc_metrics 为 Prometheus 格式
//   GET /threads                进程所有 pthread 的调用栈（线程转储）
//   GET /bthreads               bthread 状态
//   GET /flags                  查看 / 运行时修改 gflags（用于故障注入）
//   GET /hotspots/cpu           CPU profiler（需要 gperftools，未启用时会提示）
//   文档：https://brpc.apache.org/docs/builtin-services/
//         https://github.com/apache/brpc/blob/master/docs/cn/builtin_service.md
//         https://github.com/apache/brpc/blob/master/docs/cn/bvar.md
//
// 故障注入（演示降级）：
//   curl 'http://localhost:8002/flags/fail_ratio?setvalue=1'      // 100% 返回错误
//   curl 'http://localhost:8002/flags/extra_latency_ms?setvalue=300'
//   gflags 运行时修改需要注册 validator：https://github.com/apache/brpc/blob/master/docs/cn/flags.md
//
// 优雅停机：RunUntilAskedToQuit() 收到 SIGTERM/SIGINT 后停止接收新请求，
// 并在 Join() 中等待在途请求完成。https://brpc.apache.org/docs/server/basics/
// =============================================================================
#include <brpc/reloadable_flags.h>
#include <brpc/server.h>
#include <bthread/bthread.h>
#include <butil/logging.h>
#include <bvar/bvar.h>
#include <gflags/gflags.h>

#include <array>
#include <atomic>
#include <cstdint>
#include <format>
#include <random>
#include <string_view>

#include "simple/promotion/v1/promotion.pb.h"
#include "simple_otel.h"  // OpenTelemetry SERVER/CLIENT span（platform/cpp/simple_otel）

DEFINE_int32(port, 8002, "监听端口（业务 RPC 与内置 HTTP 服务共用）");
DEFINE_int32(idle_timeout_s, 60, "空闲连接超时秒数，-1 表示不关闭");
DEFINE_int32(max_concurrency, 2000, "服务端最大并发，超过直接返回 ELIMIT（自我保护限流）");
DEFINE_double(fail_ratio, 0.0, "故障注入：按该比例返回错误，0~1，可运行时修改");
DEFINE_int32(extra_latency_ms, 0, "故障注入：每个请求额外延迟（毫秒），可运行时修改");
BRPC_VALIDATE_GFLAG(fail_ratio, brpc::PassValidate);
BRPC_VALIDATE_GFLAG(extra_latency_ms, brpc::NonNegativeInteger);

namespace {

namespace pb = simple::promotion::v1;

// 业务指标：会出现在 /vars 与 /brpc_metrics 中，Prometheus 直接抓取
bvar::Adder<int64_t> g_discount_cents_total("promotion_discount_cents_total");
bvar::Adder<int64_t> g_injected_failures("promotion_injected_failures_total");

// 一条促销规则：C++20 聚合 + constexpr，规则表在编译期确定
struct Rule {
        std::string_view code;
        // 返回本规则的优惠金额（分）；不满足条件返回 0
        int64_t (*evaluate)(const pb::ApplyRequest&, int64_t already_discounted);
};

constexpr std::array kRules{
        Rule{"FULL_500_MINUS_50",
             [](const pb::ApplyRequest& r, int64_t) -> int64_t { return r.subtotal_cents() >= 50'000 ? 5'000 : 0; }},
        Rule{"BULK_3_PLUS",
             [](const pb::ApplyRequest& r, int64_t) -> int64_t { return r.total_quantity() >= 3 ? 1'000 : 0; }},
        Rule{"VIP_5_OFF",
             [](const pb::ApplyRequest& r, int64_t d) -> int64_t {
                     // 种子数据中 Alice（VIP）的 id 以 ...0001 结尾；真实实现应调用用户服务
                     return r.customer_id().ends_with("000000000001") ? (r.subtotal_cents() - d) * 5 / 100 : 0;
             }},
};

bool should_inject_failure() {
        const double ratio = FLAGS_fail_ratio;
        if (ratio <= 0) return false;
        thread_local std::mt19937_64 rng{std::random_device{}()};
        return std::uniform_real_distribution<double>{0, 1}(rng) < ratio;
}

class PromotionServiceImpl final : public pb::PromotionService {
public:
        void Apply(google::protobuf::RpcController* cntl_base, const pb::ApplyRequest* req, pb::ApplyResponse* resp,
                   google::protobuf::Closure* done) override {
                // ClosureGuard 保证无论从哪里 return 都会调用 done->Run() 发送响应
                brpc::ClosureGuard done_guard(done);
                auto* cntl = static_cast<brpc::Controller*>(cntl_base);
                simple_otel::ServerSpan span(cntl);  // 先于 done_guard 析构：span 结束后才发送响应

                if (FLAGS_extra_latency_ms > 0) {
                        // 只挂起 bthread，不阻塞 worker 线程
                        bthread_usleep(static_cast<uint64_t>(FLAGS_extra_latency_ms) * 1000);
                }
                if (should_inject_failure()) {
                        g_injected_failures << 1;
                        cntl->SetFailed(brpc::EINTERNAL, "injected failure (fail_ratio=%.2f)", FLAGS_fail_ratio);
                        return;
                }
                if (req->subtotal_cents() < 0 || req->total_quantity() < 0) {
                        cntl->SetFailed(brpc::EREQUEST, "negative subtotal or quantity");
                        return;
                }

                int64_t discount = 0;
                for (const auto& rule : kRules) {
                        if (const int64_t d = rule.evaluate(*req, discount); d > 0) {
                                discount += d;
                                resp->add_applied_rules(std::string{rule.code});
                        }
                }
                discount = std::min(discount, req->subtotal_cents());  // 优惠不能超过原价
                resp->set_discount_cents(discount);
                g_discount_cents_total << discount;

                LOG(INFO) << std::format("apply customer={} subtotal={} qty={} discount={} log_id={}",
                                         req->customer_id(), req->subtotal_cents(), req->total_quantity(), discount,
                                         cntl->log_id());
        }
};

}  // namespace

int main(int argc, char* argv[]) {
        gflags::ParseCommandLineFlags(&argc, &argv, true);
        simple_otel::Init("promotion");

        brpc::Server server;
        PromotionServiceImpl service;
        if (server.AddService(&service, brpc::SERVER_DOESNT_OWN_SERVICE) != 0) {
                LOG(ERROR) << "failed to add PromotionService";
                return 1;
        }

        brpc::ServerOptions options;
        options.idle_timeout_sec = FLAGS_idle_timeout_s;
        options.max_concurrency  = FLAGS_max_concurrency;  // 服务级并发上限，超过返回 ELIMIT

        if (server.Start(FLAGS_port, &options) != 0) {
                LOG(ERROR) << "failed to start promotion server on port " << FLAGS_port;
                return 1;
        }
        LOG(INFO) << std::format("promotion listening on :{} (baidu_std / http / h2 on the same port)", FLAGS_port);
        server.RunUntilAskedToQuit();  // 阻塞直到 SIGINT/SIGTERM，然后 Stop + Join 优雅退出
        simple_otel::Shutdown();       // flush 剩余 span
        return 0;
}
