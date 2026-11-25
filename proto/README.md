# proto —— 服务契约（gRPC 与 bRPC 共用）

- 包名遵循 `simple.<domain>.v1`，目录与包名一一对应（Buf 风格规范：https://buf.build/docs/best-practices/style-guide/）。
- 金额统一使用 **int64 分（cents）**，避免浮点误差。
- ID 统一为 **UUIDv7 字符串**（RFC 9562：https://www.rfc-editor.org/rfc/rfc9562）。
- `option cc_generic_services = true;` 只对 C++ 生效，bRPC 依赖它生成 `Service` 基类
  （https://brpc.apache.org/docs/server/basics/ ）；Go/Node 代码生成器会忽略它。
- 语言指南：proto3 https://protobuf.dev/programming-guides/proto3/ ；
  gRPC 概念：https://grpc.io/docs/what-is-grpc/core-concepts/

生成代码：`scripts/gen-proto.sh`（在容器中运行，不依赖宿主机 protoc）。
Go 生成代码提交在 `gen/go/`；C++ 代码在各服务镜像构建时生成。
