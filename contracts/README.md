# contracts —— 服务间契约（唯一的跨服务共享物）

各服务独立开发、独立发布，**服务之间只通过这里定义的契约协作**：同步调用走 gRPC / bRPC（`proto/`），
异步事件走 Kafka / RabbitMQ（`events/`）。改契约必须保持向后兼容，由 CI 强制检查（`buf breaking` 与事件样例校验）。

| 路径 | 内容 |
|---|---|
| `proto/simple/<domain>/v1/*.proto` | gRPC / bRPC 接口：order、inventory、pricing、promotion、recommendation、risk |
| `buf.yaml` / `buf.gen.yaml` | Buf v2 配置：lint（STANDARD）、breaking（FILE）、Go 代码生成 |
| `gen/go/` | 生成的 Go 代码，独立 Go module `simple/contracts`（提交到仓库；Go 服务通过 `replace` 引用） |
| `events/schemas/<type>.schema.json` | 异步事件负载（JSON Schema 2020-12）：`order.created / order.paid / order.cancelled`（生产者 order）、`payment.succeeded / payment.failed`（生产者 payment-adapter）；`x-producer` / `x-consumers` 写明谁发谁收 |
| `events/examples/`、`events/check.py` | 每个事件一个样例；`check.py` 校验 schema 与样例（并做“删掉必填字段必须失败”的反例），`--payloads` 校验真实负载（`e2e/verify-events.sh` 从运行环境的 outbox 导出） |
| `gen.sh` | 重新生成 `gen/go`（`--check`：只比较，不写入） |
| `ci.sh` | CI 入口：buf lint + buf breaking + 生成代码是否最新 + 事件 schema 校验 |

## 约定

- 包名遵循 `simple.<domain>.v1`，目录与包名一一对应（Buf 风格规范：https://buf.build/docs/best-practices/style-guide/ ）。
  proto 包名是线上协议的一部分（gRPC 方法全名 `/simple.order.v1.OrderService/...`），所以保留 `simple.` 前缀；
  仓库目录则不再带 `simple` 前缀。
- 金额统一使用 **int64 分（cents）**，避免浮点误差。
- ID 统一为 **UUIDv7 字符串**（RFC 9562：https://www.rfc-editor.org/rfc/rfc9562 ）。
- `option cc_generic_services = true;` 只对 C++ 生效，bRPC 依赖它生成 `Service` 基类
  （https://brpc.apache.org/docs/server/basics/ ）；Go/Node 代码生成器会忽略它。
- 兼容性：只加字段 / 加 RPC，不删、不改编号与类型；要废弃先标 `deprecated`，等所有调用方迁移后再删（并升 v2 包）。
  规则说明：https://buf.build/docs/breaking/rules/ 。
- 语言指南：proto3 https://protobuf.dev/programming-guides/proto3/ ；gRPC 概念：https://grpc.io/docs/what-is-grpc/core-concepts/

## 各语言怎么用

| 语言 | 方式 |
|---|---|
| Go（order / inventory / analytics） | `go.mod` 中 `require simple/contracts` + `replace simple/contracts => ../../contracts/gen/go`；镜像构建时以 BuildKit 具名上下文 `contracts=contracts/gen/go` 传入 |
| C++（pricing / promotion / risk / recommendation） | 构建时 protoc 现场生成；CMake 变量 `CONTRACTS_PROTO_DIR` 指向 `contracts/proto`，镜像构建用具名上下文 `contracts=contracts/proto` |
| Node（bff） | 运行时用 `@grpc/proto-loader` 加载 `.proto`；镜像构建用具名上下文 `contracts=contracts/proto` |

BuildKit 具名上下文：https://docs.docker.com/build/building/context/#named-contexts ；
compose 中对应 `build.additional_contexts`：https://docs.docker.com/reference/compose-file/build/#additional_contexts 。

## 常用命令

```bash
contracts/gen.sh                  # 改了 .proto 之后重新生成 Go 代码
contracts/ci.sh                   # 本地跑一遍契约 CI（只需 docker）
BASE_REF=origin/main contracts/ci.sh   # 指定 breaking 的比较基线
```

## 异步事件

传输层（与负载 schema 无关，由各语言的 relay 统一处理）：消息 id = outbox 行 id（UUIDv7，消费端 inbox 去重键），
类型 = `event_type`（RabbitMQ 的 routing key / AMQP `type`，Kafka 头 `event-type`），W3C `traceparent` 放在消息头里。
负载演进规则与 proto 相同：只加字段；schema 允许额外字段（`additionalProperties: true`），生产者先加、消费者后用。

```bash
contracts/ci.sh                    # 包含 events/check.py 自检
e2e/verify-events.sh               # 对运行中的 compose 环境：真实 outbox 负载逐条按 schema 校验（compose-smoke 会跑）
```
