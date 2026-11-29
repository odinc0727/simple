// =============================================================================
// recommendation —— 相似商品推荐（C++26 + Apache bRPC + libpq + pgvector）
// =============================================================================
// 调用关系：bff(Node.js, @grpc/grpc-js) ──h2/gRPC──▶ recommendation ──libpq──▶ PostgreSQL
//   SQL：SELECT * FROM catalog.similar_products($1::uuid, $2)
//   （pgvector 余弦距离 + HNSW 索引，见 platform/db/migrations/0003_catalog.sql）
//
// 连接池：
//   libpq 是阻塞 API。这里维护一个固定大小的连接池，借还用 bthread::Mutex + bthread::ConditionVariable，
//   等待连接时只挂起 bthread 不阻塞 worker pthread；查询本身会阻塞所在 pthread，
//   因此池大小（--pg_pool_size）应小于 bRPC worker 数（-bthread_concurrency，默认 = CPU 核数 + 1 以上）。
//   断线自动重连：查询失败且连接已断（CONNECTION_BAD）时立即 PQreset 并重试一次；借出时也会检查连接状态。
//   libpq 文档：https://www.postgresql.org/docs/current/libpq-exec.html
//   bthread 同步原语：https://github.com/apache/brpc/blob/master/docs/cn/bthread.md
//
// 降级：数据库不可用时返回 brpc::EINTERNAL，BFF 侧降级为空列表。
// 就绪：/health 只表示进程存活；数据库连通性通过 bvar recommendation_pg_up 暴露（/brpc_metrics）。
// =============================================================================
#include <brpc/server.h>
#include <bthread/condition_variable.h>
#include <bthread/mutex.h>
#include <butil/logging.h>
#include <bvar/bvar.h>
#include <gflags/gflags.h>
#include <libpq-fe.h>

#include <cstdlib>
#include <format>
#include <memory>
#include <string>
#include <vector>

#include "simple/recommendation/v1/recommendation.pb.h"
#include "simple_otel.h"  // OpenTelemetry SERVER/CLIENT span（platform/cpp/simple_otel）

DEFINE_int32(port, 8004, "监听端口");
DEFINE_string(pg_dsn, "", "libpq 连接串；为空时读取环境变量 DATABASE_URL");
DEFINE_int32(pg_pool_size, 4, "PostgreSQL 连接池大小");
DEFINE_int32(max_concurrency, 2000, "服务端最大并发");

namespace {

namespace pb = simple::recommendation::v1;

bvar::Adder<int64_t> g_queries("recommendation_queries_total");
bvar::Adder<int64_t> g_errors("recommendation_errors_total");
bvar::Adder<int64_t> g_reconnects("recommendation_pg_reconnects_total");  // 断线后重连重试次数
bvar::Status<int> g_pg_up("recommendation_pg_up", 0);
bvar::LatencyRecorder g_query_latency("recommendation_pg_query");

// RAII 包装 PGconn / PGresult
struct ConnDeleter {
        void operator()(PGconn* c) const {
                PQfinish(c);
        }
};
struct ResultDeleter {
        void operator()(PGresult* r) const {
                PQclear(r);
        }
};
using ConnPtr   = std::unique_ptr<PGconn, ConnDeleter>;
using ResultPtr = std::unique_ptr<PGresult, ResultDeleter>;

class PgPool {
public:
        PgPool(std::string dsn, int size) : dsn_(std::move(dsn)) {
                for (int i = 0; i < size; ++i) {
                        // connect_timeout：libpq 默认无限等待，数据库换 IP 重建时 PQreset 会一直阻塞 bthread；
                        // keepalives_*：对端消失时尽快发现死连接。PQreset 沿用这里的参数。
                        //   https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-PARAMKEYWORDS
                        const char* const keys[] = {"dbname",
                                                    "connect_timeout",
                                                    "keepalives",
                                                    "keepalives_idle",
                                                    "keepalives_interval",
                                                    "keepalives_count",
                                                    nullptr};
                        const char* const vals[] = {dsn_.c_str(), "5", "1", "30", "10", "3", nullptr};
                        ConnPtr c{PQconnectdbParams(keys, vals, /*expand_dbname=*/1)};
                        if (PQstatus(c.get()) != CONNECTION_OK) {
                                LOG(WARNING)
                                        << "postgres connect failed (will retry lazily): " << PQerrorMessage(c.get());
                        }
                        idle_.push_back(std::move(c));
                }
        }

        // 借出连接；用完由 Lease 析构自动归还
        class Lease {
        public:
                Lease(PgPool* p, ConnPtr c) : pool_(p), conn_(std::move(c)) {}
                ~Lease() {
                        pool_->give_back(std::move(conn_));
                }
                PGconn* get() const {
                        return conn_.get();
                }
                Lease(const Lease&)            = delete;
                Lease& operator=(const Lease&) = delete;

        private:
                PgPool* pool_;
                ConnPtr conn_;
        };

        Lease acquire() {
                std::unique_lock lock(mu_);
                while (idle_.empty()) cv_.wait(lock);
                ConnPtr c = std::move(idle_.back());
                idle_.pop_back();
                lock.unlock();
                if (PQstatus(c.get()) != CONNECTION_OK) PQreset(c.get());  // 断线重连
                return Lease{this, std::move(c)};
        }

private:
        void give_back(ConnPtr c) {
                std::lock_guard lock(mu_);
                idle_.push_back(std::move(c));
                cv_.notify_one();
        }
        std::string dsn_;
        bthread::Mutex mu_;
        bthread::ConditionVariable cv_;
        std::vector<ConnPtr> idle_;
};

class RecommendationServiceImpl final : public pb::RecommendationService {
public:
        explicit RecommendationServiceImpl(PgPool* pool) : pool_(pool) {}

        void Similar(google::protobuf::RpcController* cntl_base, const pb::SimilarRequest* req,
                     pb::SimilarResponse* resp, google::protobuf::Closure* done) override {
                brpc::ClosureGuard done_guard(done);
                auto* cntl = static_cast<brpc::Controller*>(cntl_base);
                simple_otel::ServerSpan span(cntl);  // 先于 done_guard 析构：span 结束后才发送响应
                g_queries << 1;
                const int limit           = req->limit() <= 0 ? 5 : std::min(req->limit(), 20);
                const std::string limit_s = std::to_string(limit);
                const char* params[2]     = {req->product_id().c_str(), limit_s.c_str()};

                auto lease       = pool_->acquire();
                const auto start = butil::gettimeofday_us();
                // 参数化查询，避免 SQL 注入；$1 的 uuid 格式错误会由 PostgreSQL 报错
                static constexpr const char* kSql =
                        "SELECT product_id::text, sku, name, distance FROM catalog.similar_products($1::uuid, $2::int)";
                ResultPtr res{PQexecParams(lease.get(), kSql, 2, nullptr, params, nullptr, nullptr, 0)};
                // 池中空闲连接可能已被对端关闭（数据库重启、sidecar 重建）：
                // PQstatus 只在本次使用失败后才变为 CONNECTION_BAD。只读查询，重连后立即重试一次是安全的，
                // 避免数据库恢复后每条池连接各失败一次请求。
                //   https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-PQRESET
                if (PQresultStatus(res.get()) != PGRES_TUPLES_OK && PQstatus(lease.get()) == CONNECTION_BAD) {
                        g_reconnects << 1;
                        PQreset(lease.get());
                        res.reset(PQexecParams(lease.get(), kSql, 2, nullptr, params, nullptr, nullptr, 0));
                }
                g_query_latency << (butil::gettimeofday_us() - start);

                if (PQresultStatus(res.get()) != PGRES_TUPLES_OK) {
                        g_errors << 1;
                        g_pg_up.set_value(PQstatus(lease.get()) == CONNECTION_OK ? 1 : 0);
                        const std::string err = PQresultErrorMessage(res.get());
                        // 22P02：invalid_text_representation（uuid 格式错误）→ 请求错误；其余 → 内部错误
                        const char* state    = PQresultErrorField(res.get(), PG_DIAG_SQLSTATE);
                        const bool bad_input = state != nullptr && std::string_view{state} == "22P02";
                        cntl->SetFailed(bad_input ? brpc::EREQUEST : brpc::EINTERNAL, "%s", err.c_str());
                        return;
                }
                g_pg_up.set_value(1);
                for (int i = 0; i < PQntuples(res.get()); ++i) {
                        auto* p = resp->add_products();
                        p->set_product_id(PQgetvalue(res.get(), i, 0));
                        p->set_sku(PQgetvalue(res.get(), i, 1));
                        p->set_name(PQgetvalue(res.get(), i, 2));
                        p->set_distance(std::strtod(PQgetvalue(res.get(), i, 3), nullptr));
                }
        }

private:
        PgPool* pool_;
};

}  // namespace

int main(int argc, char* argv[]) {
        gflags::ParseCommandLineFlags(&argc, &argv, true);
        simple_otel::Init("recommendation");
        std::string dsn = FLAGS_pg_dsn;
        if (dsn.empty()) {
                const char* env = std::getenv("DATABASE_URL");
                // 默认 DSN 不含密码：密码由 scripts/gen-secrets.py 生成，经 DATABASE_URL 注入
                dsn = env != nullptr ? env : "postgresql://recommendation_svc@postgres:5432/simple";
        }
        PgPool pool(dsn, FLAGS_pg_pool_size);

        brpc::Server server;
        RecommendationServiceImpl service(&pool);
        if (server.AddService(&service, brpc::SERVER_DOESNT_OWN_SERVICE) != 0) {
                LOG(ERROR) << "failed to add RecommendationService";
                return 1;
        }
        brpc::ServerOptions options;
        options.max_concurrency = FLAGS_max_concurrency;
        if (server.Start(FLAGS_port, &options) != 0) {
                LOG(ERROR) << "failed to start recommendation server on port " << FLAGS_port;
                return 1;
        }
        LOG(INFO) << std::format("recommendation listening on :{}, pg_pool_size={}", FLAGS_port, FLAGS_pg_pool_size);
        server.RunUntilAskedToQuit();
        simple_otel::Shutdown();  // flush 剩余 span
        return 0;
}
