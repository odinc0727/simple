// =============================================================================
// risk —— 下单风控服务（C++26 + Apache bRPC）
// =============================================================================
// 调用关系：order(Go) ──h2/gRPC──▶ risk
//
// 规则（演示用，阈值都可通过 gflags 运行时调整：curl 'localhost:8003/flags/reject_amount_cents?setvalue=...'）：
//   AMOUNT_REVIEW   金额 >= review_amount_cents          +40 分
//   AMOUNT_REJECT   金额 >= reject_amount_cents          +80 分
//   BULK_QUANTITY   件数 >= 50                           +20 分
//   VELOCITY        同一客户 60 秒内 >= velocity_limit 次 +50 分（进程内滑动窗口）
//   BAD_COORDINATE  收货坐标非法（超出经纬度范围）       +100 分
// 决策：score >= 80 → REJECT；>= 40 → REVIEW；否则 APPROVE
//
// 并发：bRPC 的处理函数运行在 bthread 上，可能在不同 pthread 间迁移，
// 因此共享状态使用 bthread::Mutex（不会阻塞 worker pthread）：
//   https://github.com/apache/brpc/blob/master/docs/cn/bthread.md
// 可观测性：/health /status /vars /brpc_metrics /threads /bthreads /flags /rpcz（见 promotion/src/main.cpp）
// =============================================================================
#include <brpc/reloadable_flags.h>
#include <brpc/server.h>
#include <bthread/mutex.h>
#include <butil/logging.h>
#include <bvar/bvar.h>
#include <gflags/gflags.h>

#include <chrono>
#include <cmath>
#include <cstdint>
#include <deque>
#include <format>
#include <string>
#include <unordered_map>

#include "simple/risk/v1/risk.pb.h"
#include "simple_otel.h"  // OpenTelemetry SERVER/CLIENT span（platform/cpp/simple_otel）

DEFINE_int32(port, 8003, "监听端口（baidu_std / HTTP / h2-gRPC 共用）");
DEFINE_int64(review_amount_cents, 500'000, "金额达到该值（分）进入人工复核");
DEFINE_int64(reject_amount_cents, 5'000'000, "金额达到该值（分）直接拒绝");
DEFINE_int32(velocity_limit, 20, "同一客户 60 秒内下单评估次数上限");
DEFINE_int32(max_concurrency, 4000, "服务端最大并发");
BRPC_VALIDATE_GFLAG(review_amount_cents, brpc::PositiveInteger);
BRPC_VALIDATE_GFLAG(reject_amount_cents, brpc::PositiveInteger);
BRPC_VALIDATE_GFLAG(velocity_limit, brpc::PositiveInteger);

namespace {

namespace pb = simple::risk::v1;
using Clock  = std::chrono::steady_clock;

bvar::Adder<int64_t> g_approve("risk_decision_approve_total");
bvar::Adder<int64_t> g_review("risk_decision_review_total");
bvar::Adder<int64_t> g_reject("risk_decision_reject_total");

// 进程内滑动窗口计数器：记录每个客户最近 60 秒内的请求时间点
class VelocityTracker {
public:
        // 记录一次请求并返回窗口内（含本次）的次数
        int hit(const std::string& customer) {
                const auto now = Clock::now();
                std::lock_guard lock(mu_);
                auto& q = hits_[customer];
                while (!q.empty() && now - q.front() > std::chrono::seconds(60)) q.pop_front();
                q.push_back(now);
                if (hits_.size() > 100'000) gc(now);  // 防止客户数无限增长
                return static_cast<int>(q.size());
        }

private:
        void gc(Clock::time_point now) {
                std::erase_if(hits_, [&](const auto& kv) {
                        return kv.second.empty() || now - kv.second.back() > std::chrono::seconds(60);
                });
        }
        bthread::Mutex mu_;
        std::unordered_map<std::string, std::deque<Clock::time_point>> hits_;
};

class RiskServiceImpl final : public pb::RiskService {
public:
        void Assess(google::protobuf::RpcController* cntl_base, const pb::AssessRequest* req, pb::AssessResponse* resp,
                    google::protobuf::Closure* done) override {
                brpc::ClosureGuard done_guard(done);
                auto* cntl = static_cast<brpc::Controller*>(cntl_base);
                simple_otel::ServerSpan span(cntl);  // 先于 done_guard 析构：span 结束后才发送响应
                if (req->customer_id().empty() || req->total_cents() < 0) {
                        cntl->SetFailed(brpc::EREQUEST, "customer_id required and total_cents must be >= 0");
                        return;
                }

                int score = 0;
                auto add  = [&](int points, std::string_view reason) {
                        score += points;
                        resp->add_reasons(std::string{reason});
                };
                if (req->total_cents() >= FLAGS_reject_amount_cents)
                        add(80, "AMOUNT_REJECT");
                else if (req->total_cents() >= FLAGS_review_amount_cents)
                        add(40, "AMOUNT_REVIEW");
                if (req->total_quantity() >= 50) add(20, "BULK_QUANTITY");
                if (velocity_.hit(req->customer_id()) > FLAGS_velocity_limit) add(50, "VELOCITY");
                if (!std::isfinite(req->ship_to_lon()) || std::abs(req->ship_to_lon()) > 180 ||
                    !std::isfinite(req->ship_to_lat()) || std::abs(req->ship_to_lat()) > 90) {
                        add(100, "BAD_COORDINATE");
                }

                score = std::min(score, 100);
                resp->set_score(score);
                if (score >= 80) {
                        resp->set_decision(pb::DECISION_REJECT);
                        g_reject << 1;
                } else if (score >= 40) {
                        resp->set_decision(pb::DECISION_REVIEW);
                        g_review << 1;
                } else {
                        resp->set_decision(pb::DECISION_APPROVE);
                        g_approve << 1;
                }
                if (score >= 40) {
                        LOG(INFO) << std::format("risk customer={} total={} score={}", req->customer_id(),
                                                 req->total_cents(), score);
                }
        }

private:
        VelocityTracker velocity_;
};

}  // namespace

int main(int argc, char* argv[]) {
        gflags::ParseCommandLineFlags(&argc, &argv, true);
        simple_otel::Init("risk");
        brpc::Server server;
        RiskServiceImpl service;
        if (server.AddService(&service, brpc::SERVER_DOESNT_OWN_SERVICE) != 0) {
                LOG(ERROR) << "failed to add RiskService";
                return 1;
        }
        brpc::ServerOptions options;
        options.max_concurrency = FLAGS_max_concurrency;
        if (server.Start(FLAGS_port, &options) != 0) {
                LOG(ERROR) << "failed to start risk server on port " << FLAGS_port;
                return 1;
        }
        LOG(INFO) << std::format("risk listening on :{}", FLAGS_port);
        server.RunUntilAskedToQuit();
        simple_otel::Shutdown();  // flush 剩余 span
        return 0;
}
