#!/usr/bin/env bash
# =============================================================================
# 一键启动 compose 环境：先生成 / 补齐本地密钥，再 docker compose up
#   用法：scripts/compose-up.sh                     # 业务服务 + Kafka
#         scripts/compose-up.sh --profile obs       # 连同可观测性（Prometheus/Grafana/Tempo/Loki/Collector）
#   其余参数原样传给 `docker compose up -d --build`，如：scripts/compose-up.sh --profile obs order
# 密钥：scripts/gen-secrets.py 幂等（已有值保留），产物 deploy/compose/.env 与 rabbitmq/users.local.json 均不提交。
#   Compose 自动读取 compose 文件同目录的 .env：
#   https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/#env-file
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$ROOT/scripts/gen-secrets.py"

# 全局参数（--profile）必须放在子命令 up 之前，其余参数放在 up 之后
global=() rest=() obs=false
while (($#)); do
  case "$1" in
    --profile) global+=("$1" "$2"); [[ "$2" == obs ]] && obs=true; shift 2 ;;
    *) rest+=("$1"); shift ;;
  esac
done

# 没有 obs（没有 Collector）时关闭各服务的 OTel SDK：既避免导出失败的告警日志，也避免 OTLP/gRPC 导出器
#   把 otel-collector 解析到错误地址后一直卡住（详见 compose.yaml 头部“启动顺序”）。
# 之后带 --profile obs 再运行本脚本时，OTEL_SDK_DISABLED 由 true 变 false → 服务配置变化 → Compose 自动重建服务，
#   重建时 Collector 已按 depends_on 先启动，导出器解析到正确地址。用户显式设置的 OTEL_SDK_DISABLED 优先。
if [[ -z "${OTEL_SDK_DISABLED:-}" ]]; then
  if $obs; then export OTEL_SDK_DISABLED=false; else export OTEL_SDK_DISABLED=true; fi
fi
echo "OTEL_SDK_DISABLED=$OTEL_SDK_DISABLED"
# ${arr[@]+"${arr[@]}"}：兼容 macOS 自带 bash 3.2（set -u 下展开空数组会报 unbound variable）
# compose 里的镜像 FROM 这些本地基础镜像（不在任何镜像仓库），先构建（已构建过时缓存命中，几秒完成）
"$ROOT/platform/db/build-images.sh"
"$ROOT/platform/cpp/build-images.sh"
exec docker compose -f "$ROOT/deploy/compose/compose.yaml" ${global[@]+"${global[@]}"} up -d --build --wait ${rest[@]+"${rest[@]}"}
