# 版本清单与来源

> 核实时间：**2026-11-25（Asia/Shanghai）**。原则：一律使用当时最新稳定版并**精确固定**（镜像 tag、模块版本），
> 升级时修改本表 + 对应 Dockerfile / go.mod / package.json，并在提交信息中注明。
> 核实方式：官方发布页 / 官方包仓库 API（Docker Hub、proxy.golang.org、npm registry、PyPI、GitHub Releases、endoflife.date）。

## 语言与编译器

| 技术 | 固定版本 | 语法标准 | 来源 |
|---|---|---|---|
| Go | **1.27.4**（镜像 `golang:1.27.4-trixie`） | `go 1.27`（go.mod） | https://go.dev/dl/?mode=json ；https://go.dev/doc/devel/release |
| GCC（C/C++） | 最新 **16.2**；bRPC 服务实际使用 **15.3**（镜像 `gcc:15.3.0-trixie`，见下方偏离说明） | C++：`-std=c++26`；C：`-std=c23` | https://gcc.gnu.org/ ；https://gcc.gnu.org/projects/cxx-status.html ；https://hub.docker.com/_/gcc |
| Python | **3.15.2**（镜像 `python:3.15.2-slim-trixie`） | 3.15 | https://www.python.org/downloads/ ；https://endoflife.date/python |
| Node.js | **26.13.1 LTS (Lithium)** | — | https://nodejs.org/dist/index.json ；https://nodejs.org/en/about/previous-releases |
| TypeScript | **7.0.2** | — | https://www.npmjs.com/package/typescript |

## 基础设施

| 技术 | 固定版本 | 来源 |
|---|---|---|
| PostgreSQL | **19.0**（镜像基于 `postgis/postgis:19-3.7`） | https://www.postgresql.org/ ；https://endoflife.date/postgresql |
| PostGIS | **3.7** | https://hub.docker.com/r/postgis/postgis/tags ；https://postgis.net/documentation/ |
| pgvector | **0.8.7**（apt 包 `postgresql-19-pgvector`） | https://github.com/pgvector/pgvector ；https://hub.docker.com/r/pgvector/pgvector/tags |
| RabbitMQ | **4.4.1**（镜像 `rabbitmq:4.4.1-management`） | https://github.com/rabbitmq/rabbitmq-server/releases ；https://www.rabbitmq.com/docs |
| Apache bRPC | **1.18.0** | https://github.com/apache/brpc/releases ；https://brpc.apache.org/docs/ |
| Apache Kafka（M8，KRaft） | **4.4.0**（镜像 `apache/kafka:4.4.0`，2026-10-22） | https://kafka.apache.org/downloads ；https://hub.docker.com/r/apache/kafka/tags ；https://kafka.apache.org/documentation/#kraft |
| Strimzi（K8S 中的 Kafka Operator） | **1.3.1**（2026-11-04；Helm OCI chart `oci://quay.io/strimzi-helm/strimzi-kafka-operator`，API `kafka.strimzi.io/v1`） | https://github.com/strimzi/strimzi-kafka-operator/releases ；https://strimzi.io/docs/operators/latest/deploying |
| Apache Kafka（K8S，Strimzi 管理） | **4.3.2**（镜像 `quay.io/strimzi/kafka:1.3.1-kafka-4.3.2`）——Strimzi 1.3.1 支持的最高版本，低于 compose 的 4.4.0，属于已记录的例外 | https://strimzi.io/downloads/ （各 Strimzi 版本支持的 Kafka 版本表） |
| opentelemetry-cpp（C++ 服务，静态库，仅 OTLP/HTTP） | **v1.30.0**（2026-10-22） | https://github.com/open-telemetry/opentelemetry-cpp/releases ；https://opentelemetry.io/docs/languages/cpp/ |
| Docker Engine（box 上验证所用） | 29.10.1 | https://github.com/moby/moby/releases |
| Docker Compose | v5.8.0 | https://github.com/docker/compose/releases |
| Apache APISIX | **3.21.0** | https://github.com/apache/apisix/releases ；https://apisix.apache.org/docs/apisix/getting-started/README/ |
| Istio | **1.32.0** | https://github.com/istio/istio/releases ；https://istio.io/latest/docs/ |
| Kubernetes Gateway API（CRD，standard 通道） | **v1.7.0**（2026-10-29；`standard-install.yaml`，`kubectl apply --server-side`） | https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0 ；https://gateway-api.sigs.k8s.io/guides/getting-started/#install-standard-channel |
| kind | **v0.33.0**（节点镜像 `kindest/node:v1.37.0`） | https://github.com/kubernetes-sigs/kind/releases ；https://kind.sigs.k8s.io/ |
| Kubernetes | v1.37.x | https://github.com/kubernetes/kubernetes/releases |
| Helm | **v4.3.2** | https://github.com/helm/helm/releases ；https://helm.sh/docs/ |
| Kustomize | **v5.8.3** | https://github.com/kubernetes-sigs/kustomize/releases |
| Prometheus | **v3.16.0** | https://github.com/prometheus/prometheus/releases ；https://prometheus.io/docs/ |
| Grafana | **13.3.2** | https://github.com/grafana/grafana/releases ；https://grafana.com/docs/grafana/latest/ |
| Loki | **3.7.10** | https://github.com/grafana/loki/releases |
| Tempo | **3.1.1** | https://github.com/grafana/tempo/releases |
| OpenTelemetry Collector | **0.166.0** | https://github.com/open-telemetry/opentelemetry-collector-releases/releases |
| nginx（前端静态托管） | **1.31.10**（镜像 `nginx:1.31.10-alpine`） | https://nginx.org/en/CHANGES ；https://hub.docker.com/_/nginx |
| prometheus-community/prometheus Helm chart | **30.0.1**（app v3.16.0；子 chart alertmanager 2.5.2、kube-state-metrics 9.1.0） | https://github.com/prometheus-community/helm-charts |
| Alertmanager | **v0.35.1**（compose 镜像 `prom/alertmanager:v0.35.1`；K8S 由上面的子 chart 部署同一版本） | https://github.com/prometheus/alertmanager/releases ；https://prometheus.io/docs/alerting/latest/alertmanager/ |
| kube-state-metrics | **v2.20.0** | https://github.com/kubernetes/kube-state-metrics/releases |
| postgres_exporter | **v0.21.1**（镜像 `prometheuscommunity/postgres-exporter:v0.21.1`） | https://github.com/prometheus-community/postgres_exporter/releases |
| kafka_exporter（compose；K8S 用 Strimzi 内置的 Kafka Exporter） | **v1.11.0**（镜像 `danielqsj/kafka-exporter:v1.11.0`） | https://github.com/danielqsj/kafka_exporter/releases |
| alert-sink 运行镜像 | `python:3.15.2-slim-trixie`（只用标准库） | https://hub.docker.com/_/python |
| C 依赖（payment-adapter，Debian trixie 包） | libmicrohttpd 1.0.1、librabbitmq 0.15（上游最新 0.18.1）、jansson 2.14、libpq 19、OpenSSL 3 | https://www.gnu.org/software/libmicrohttpd/ ；https://github.com/alanxz/rabbitmq-c/releases ；https://jansson.readthedocs.io/ |
| k6 | **2.4.0**（镜像 `grafana/k6:2.4.0`） | https://github.com/grafana/k6/releases ；https://grafana.com/docs/k6/latest/ |
| Redis | **8.12.0**（镜像 `redis:8.12.0-trixie`） | https://github.com/redis/redis/releases ；https://hub.docker.com/_/redis |
| redis_exporter | **v1.99.0**（镜像 `oliver006/redis_exporter:v1.99.0`） | https://github.com/oliver006/redis_exporter/releases |
| Patroni | **4.1.5**（镜像 `simple/patroni:19-4.1.5`，基于本仓库 PG19 镜像） | https://github.com/patroni/patroni/releases ；https://patroni.readthedocs.io/en/latest/ |
| etcd | **v3.7.4**（镜像 `quay.io/coreos/etcd:v3.7.4`，distroless，含 `/usr/local/bin/etcdctl`） | https://github.com/etcd-io/etcd/releases |
| HAProxy | **3.4.8**（镜像 `haproxy:3.4.8-alpine`） | https://www.haproxy.org/ ；https://hub.docker.com/_/haproxy |
| CloudNativePG（K8S PostgreSQL Operator） | **1.30.2**（清单 `cnpg-1.30.2.yaml`，镜像 `ghcr.io/cloudnative-pg/cloudnative-pg:1.30.2`） | https://github.com/cloudnative-pg/cloudnative-pg/releases ；https://cloudnative-pg.io/docs/1.30/ |
| cert-manager（K8S；RabbitMQ Cluster Operator 2.20+ 依赖） | **v1.21.3**（清单 `https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml`） | https://github.com/cert-manager/cert-manager/releases ；https://cert-manager.io/docs/installation/kubectl/ |
| metrics-server（K8S HPA 的资源指标来源；kind 上追加 `--kubelet-insecure-tls`） | **v0.9.1**（`https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1/components.yaml`） | https://github.com/kubernetes-sigs/metrics-server/releases ；https://github.com/kubernetes-sigs/metrics-server#configuration |
| RabbitMQ Cluster Operator（K8S） | **2.23.3**（清单 `https://github.com/rabbitmq/cluster-operator/releases/download/v2.23.3/cluster-operator.yml`，镜像 `ghcr.io/rabbitmq/cluster-operator:2.23.3`） | https://github.com/rabbitmq/cluster-operator/releases ；https://www.rabbitmq.com/kubernetes/operator/install-operator |

## Gateway API（入口与网格路由，核实日期 2026-11-27，Asia/Shanghai）

ingress-nginx 社区已停止维护。本项目从来没有用过 ingress-nginx 或 Ingress 资源；K8S 的入口与网格内路由都迁到了 Kubernetes Gateway API。以下每条都来自官方发布物或源码，并在 kind 上实测（`deploy/k8s/README.md` 第 12 节）。

| 项目 | 核实结论 | 来源 |
|---|---|---|
| Gateway API 最新稳定版 | **v1.7.0**（2026-10-29）；上一个稳定版 v1.6.3（2026-10-06） | https://github.com/kubernetes-sigs/gateway-api/releases |
| standard 通道包含的 CRD（v1.7.0） | GatewayClass、Gateway、HTTPRoute、GRPCRoute、ReferenceGrant、BackendTLSPolicy、ListenerSet、TCPRoute、TLSRoute、UDPRoute（均为 v1），外加一个 ValidatingAdmissionPolicy `safe-upgrades`（阻止降级到 v1.6 及以下） | `standard-install.yaml`（同上发布页附件） |
| HTTPRoute 超时 | `rules[].timeouts.request` / `backendRequest`，standard 通道 | GEP-1742 https://gateway-api.sigs.k8s.io/geps/gep-1742/ |
| HTTPRoute 重试 | `rules[].retry`（`attempts` / `codes` / `backoff`）在 **v1.7.0 进入 standard 通道**；语义为"只重试后端没有处理的请求" | 发布说明 https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0 ；GEP-1731 https://gateway-api.sigs.k8s.io/geps/gep-1731/ |
| GRPCRoute | v1（standard）规则字段只有 `matches` / `filters` / `backendRefs` / `name`，**没有 timeouts 与 retry**（experimental 通道也只多一个 `sessionPersistence`） | 从 v1.7.0 的 standard / experimental CRD schema 读出 |
| Istio 1.32.0 对 Gateway API 入口的支持 | 支持；`PILOT_ENABLE_GATEWAY_API`、自动部署控制器、GatewayClass 控制器默认开启；GatewayClass `istio` 由 istiod 自动创建；按 Gateway 自动生成 Deployment / Service，可用 `infrastructure.parametersRef` 指向 ConfigMap 定制（键：`deployment` / `service` / `serviceAccount` / `horizontalPodAutoscaler` / `podDisruptionBudget`，HPA 与 PDB 只有出现对应键才创建） | https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/ ；源码 `pilot/pkg/features/experimental.go`、`pilot/pkg/config/kube/gatewaycommon/deploymentcontroller.go`（tag 1.32.0） |
| Istio 1.32.0 对 GAMMA（parentRef 为 Service 的网格 HTTPRoute）的支持 | 支持（Gateway API 官方实现页："Istio also fully supports the GAMMA initiative"；Istio 文档 Mesh Traffic 一节） | https://gateway-api.sigs.k8s.io/implementations/ ；https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/#mesh-traffic |
| Istio 1.32.0 如何翻译 HTTPRoute 重试 / 超时 | `retry` 出现时 retryOn 固定为 `connect-failure,refused-stream,unavailable,cancelled`（再加 `codes`），`attempts` 缺省 2；`timeouts.request` → 路由超时；`backendRequest` 在有 retry 时为 perTryTimeout | 源码 `pilot/pkg/config/kube/gateway/conversion.go` 的 `convertHTTPRoute`（tag 1.32.0） |
| Istio 1.32.0 如何翻译 GRPCRoute | `convertGRPCRoute` 只处理匹配、请求 / 响应头、镜像，不生成超时与重试 → 本项目 gRPC 端口也用 HTTPRoute | 同上 |
| Istio 1.32.0 与 CRD 版本 | 官方文档的安装命令与 Istio 的 go.mod 都是 **v1.6.1**；Istio 只规定最低 CRD 版本（GRPCRoute ≥ v1.1、BackendTLSPolicy ≥ v1.4、TLSRoute ≥ v1.5、TCPRoute ≥ v1.6），没有上限。本仓库用 v1.7.0：kind 上 Gateway `Programmed=True`、9 个 HTTPRoute `Accepted` / `ResolvedRefs=True`，`istioctl analyze` 没有与 Gateway API 相关的告警，`istioctl proxy-config routes` 中的超时 / 重试与清单一致 | 源码 `go.mod`、`pkg/config/schema/gatewayapi/minimumversions.go`（tag 1.32.0） |
| Apache APISIX Ingress Controller | 最新 **2.2.0**（2026-08-18），基于 Gateway API **1.6.0**；发布说明要求用 server-side apply 安装 **experimental** 通道的 v1.6.0 CRD；插件、消费者等要用它自己的 CRD 表达 | https://github.com/apache/apisix-ingress-controller/releases/tag/2.2.0 ；`go.mod`（tag 2.2.0） |

入口方案的选择（Istio 实现 Gateway API，APISIX 继续 standalone）和理由见 [deploy/k8s/README.md](../deploy/k8s/README.md) 第 1 节。

## Go 模块（proxy.golang.org `@latest`）

| 模块 | 版本 | 文档 |
|---|---|---|
| google.golang.org/grpc | v1.85.0 | https://grpc.io/docs/languages/go/ |
| google.golang.org/protobuf | v1.36.12 | https://protobuf.dev/reference/go/ |
| protoc-gen-go-grpc | v1.6.2 | https://pkg.go.dev/google.golang.org/grpc/cmd/protoc-gen-go-grpc |
| github.com/jackc/pgx/v5 | v5.13.0 | https://pkg.go.dev/github.com/jackc/pgx/v5 |
| github.com/rabbitmq/amqp091-go | v1.17.0 | https://pkg.go.dev/github.com/rabbitmq/amqp091-go |
| github.com/prometheus/client_golang | v1.25.0 | https://pkg.go.dev/github.com/prometheus/client_golang |
| go.opentelemetry.io/otel（sdk / otlptracegrpc 同版本） | v1.47.0 | https://opentelemetry.io/docs/languages/go/ |
| go.opentelemetry.io/contrib/.../otelgrpc、otelhttp | v0.72.0 | https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc |
| github.com/exaring/otelpgx | v0.13.0 | https://github.com/exaring/otelpgx |
| github.com/twmb/franz-go（kgo；kmsg v1.15.2） | v1.22.3 | https://pkg.go.dev/github.com/twmb/franz-go/pkg/kgo ；https://github.com/twmb/franz-go |
| github.com/redis/go-redis/v9 | v9.24.0 | https://pkg.go.dev/github.com/redis/go-redis/v9 ；https://github.com/redis/go-redis |

## 前端 / BFF（npm registry `latest`）

| 包 | 版本 | 文档 |
|---|---|---|
| react / react-dom | 19.3.1 | https://react.dev/ |
| vite | 8.3.8 | https://vite.dev/guide/ |
| @vitejs/plugin-react | 6.3.0 | https://github.com/vitejs/vite-plugin-react |
| @apollo/client | 4.3.8 | https://www.apollographql.com/docs/react |
| graphql | 17.1.0 | https://graphql.org/graphql-js/ |
| graphql-yoga | 6.1.1 | https://the-guild.dev/graphql/yoga-server/docs |
| @grpc/grpc-js | 1.14.7 | https://grpc.io/docs/languages/node/ |
| @grpc/proto-loader | 0.8.1 | https://www.npmjs.com/package/@grpc/proto-loader |
| @graphql-yoga/plugin-prometheus / @prometheus-io/client | 7.1.1 / **0.16.1**（`prom-client` 改名后的官方后继，Prometheus 子项目；插件对 `prom-client ^15` 的 peer 依赖用 npm `overrides` 指向同一个包，不再安装已弃用的 prom-client） | https://the-guild.dev/graphql/yoga-server/docs/features/monitoring ；https://github.com/prometheus/client_js ；https://docs.npmjs.com/cli/configuring-npm/package-json#overrides |
| pg / @types/pg | 8.23.1 / 8.23.1 | https://node-postgres.com/ |
| ioredis | 6.1.0 | https://github.com/redis/ioredis ；https://www.npmjs.com/package/ioredis |
| @opentelemetry/sdk-node、exporter-trace-otlp-grpc、instrumentation、instrumentation-http/-grpc | 0.301.2 | https://opentelemetry.io/docs/languages/js/ |
| @opentelemetry/api / resources / semantic-conventions | 1.10.0 / 3.1.1 / 1.45.0 | 同上 |
| @opentelemetry/instrumentation-pg / -undici；import-in-the-middle | 0.78.0 / 0.35.1；3.7.0 | https://github.com/nodejs/import-in-the-middle |
| rxjs（Apollo 4 peer） | 7.8.2 | https://rxjs.dev/ |
| puppeteer-core（前端无头冒烟） | 25.18.1 | https://pptr.dev/ |
| tsx / @types/node / @types/react / @types/react-dom | 4.23.15 / 26.6.10 / 19.3.3 / 19.3.0 | — |

## Python（PyPI）

| 包 | 版本 | 文档 |
|---|---|---|
| aio-pika | 10.2.3 | https://docs.aio-pika.com/ |
| psycopg | 3.3.9 | https://www.psycopg.org/psycopg3/docs/ |
| prometheus-client | 0.26.0 | https://prometheus.github.io/client_python/ |
| py-spy | 0.4.4 | https://github.com/benfred/py-spy |
| psycopg-pool | 3.3.3 | https://www.psycopg.org/psycopg3/docs/advanced/pool.html |
| opentelemetry-api / -sdk / -exporter-otlp-proto-grpc | 1.45.2 | https://opentelemetry.io/docs/languages/python/ |
| jsonschema（契约 CI：`contracts/events/check.py`，Draft 2020-12） | 4.26.0 | https://python-jsonschema.readthedocs.io/ |

## CI / 静态检查工具（核实日期 2026-11-25，GitHub releases `latest`）

| 工具 | 版本 | 文档 |
|---|---|---|
| actions/checkout | v7（7.0.1） | https://github.com/actions/checkout |
| Ruff | 0.17.6（镜像 ghcr.io/astral-sh/ruff:0.17.6，target py315） | https://docs.astral.sh/ruff/ |
| ShellCheck | 0.11.0（镜像 koalaman/shellcheck:v0.11.0） | https://www.shellcheck.net/ |
| Buf（契约 lint / breaking / 生成） | 1.75.0（镜像 bufbuild/buf:1.75.0） | https://buf.build/docs/ |
| actionlint | 1.7.12（镜像 rhysd/actionlint:1.7.12） | https://github.com/rhysd/actionlint |
| kustomize（CI lint job） | 5.8.3 | https://kubectl.docs.kubernetes.io/installation/kustomize/ |
| act（本地验证工作流，不进入仓库） | 0.2.98，runner 镜像 catthehacker/ubuntu:act-24.04 | https://nektosact.com/ |

## 已知“未使用最新大版本”的偏离（必须说明理由）

| 项 | 实际 | 最新 | 原因 |
|---|---|---|---|
| bRPC 依赖的 protobuf / gflags / leveldb（C++） | Debian trixie 发行版包（protobuf 3.21.x） | protobuf v36.2（https://github.com/protocolbuffers/protobuf/releases） | bRPC 1.18.0 以发行版 protobuf 为基准；新版 protobuf C++ 强依赖 abseil 且 API 有破坏性变更，混用会导致 bRPC 编译失败。待 bRPC 官方支持后升级。 |
| C++ 编译器（bRPC 服务） | GCC 15.3 | GCC 16.2 | box 实测：GCC 16.2 编译的 bRPC 1.18.0 在并发 HTTP/gRPC 请求下崩溃（`bthread sched_to itself!`、`Over dereferenced VRefId`）；GCC 15.3 同样压力（400 并发请求）稳定。待 bRPC 修复后切回 16。 |
| bRPC 编译选项 | 删除了 CMakeLists 中的 `__STRICT_ANSI__` 定义 | — | GCC 16 下该宏导致（GCC 15 不受影响，补丁保留以便升级） libstdc++ `__int128` 特化重复定义（box 实测报错），见 platform/cpp/images/brpc-base/Dockerfile 注释 |
| Apache Kafka（仅 K8S） | 4.3.2（Strimzi 1.3.1 管理） | 4.4.0（compose 使用） | Strimzi 1.3.1（核实时最新）支持的最高 Kafka 为 4.3.2；等 Strimzi 支持 4.4 后把 `kafka.yaml` 的 version / metadataVersion 一起升级 |
| librabbitmq（payment-adapter） | 0.15（Debian trixie） | 0.18.1 | 使用发行版包避免自行编译；用到的 API（confirm select、basic.publish、heartbeat）在 0.15 中均已提供 |
| Istio 安装方式 | istioctl 1.32.0（IstioOperator 文件） | Helm chart | 官方 Helm 仓库索引与 OCI 仓库在核实时（2026-11-25）尚无 1.32.0 chart |
| CloudNativePG 官方支持的 PostgreSQL | 本仓库 PG **19** 镜像跑在 CNPG **1.30.2** 上 | CNPG 1.30.x 文档写明支持 PG 15–18（https://cloudnative-pg.io/docs/1.30/supported_releases/ ）；PG 19 支持从 1.31.0-rc1 起（其发布说明 “PostgreSQL 19 support”） | 应用栈统一 PG 19。1.30.2 是核实时（2026-11-26）的最新稳定版；2026-11-27 UTC+8 复核 GitHub releases：最新稳定版仍是 v1.30.2（2026-11-17 发布），v1.31.0-rc1（2026-11-25）是预发布。CNPG 文档站已从 `/documentation/<版本>/` 迁到 `/docs/<版本>/`（旧地址 404），仓库内链接已全部改为新地址。已在 kind 上实测初始化、3 实例流复制（quorum）、主库故障切换（19.8s）成功；待 1.31 正式版发布后再去掉本例外说明。 |

