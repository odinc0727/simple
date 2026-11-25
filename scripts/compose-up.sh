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
global=() rest=()
while (($#)); do
  case "$1" in
    --profile) global+=("$1" "$2"); shift 2 ;;
    *) rest+=("$1"); shift ;;
  esac
done

# ${arr[@]+"${arr[@]}"}：兼容 macOS 自带 bash 3.2（set -u 下展开空数组会报 unbound variable）
exec docker compose -f "$ROOT/deploy/compose/compose.yaml" ${global[@]+"${global[@]}"} up -d --build --wait ${rest[@]+"${rest[@]}"}
