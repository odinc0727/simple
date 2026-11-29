#!/usr/bin/env python3
"""生成本地开发用的全部密钥（仓库里不再提交任何明文密码 / 密钥）。

用法（在仓库根目录）::

    scripts/gen-secrets.py            # 幂等：已有的值保留，只补齐缺失项，并重新渲染 RabbitMQ 用户定义
    scripts/gen-secrets.py --rotate   # 轮换：全部重新生成（已有数据卷里的 PostgreSQL 超级用户密码不会随之改变，见下文）

产物（均已被 .gitignore 忽略，绝不提交）：

* ``deploy/compose/.env``
    Compose 会自动读取 compose 文件所在目录（项目目录）下的 ``.env`` 做变量插值：
    https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/#env-file
    K8S 用 ``scripts/k8s-secrets.sh`` 从同一个文件创建 Secret，两套环境密钥一致、只有一个来源。
* ``deploy/compose/rabbitmq/users.local.json``
    RabbitMQ 用户与权限定义（密码以加盐 SHA-256 哈希保存）。RabbitMQ 启动时导入整个
    ``/etc/rabbitmq/definitions.d`` 目录：提交到仓库的 ``definitions.json``（交换机 / 队列 / 策略，不含用户）
    + 本文件（只含用户）。注意：只要配置了启动导入定义，RabbitMQ **不会**再创建默认用户，
    因此 ``RABBITMQ_DEFAULT_USER/PASS`` 在本项目中无效（2026-11-25 用 rabbitmq:4.4.1 实测）。
    https://www.rabbitmq.com/docs/definitions#import-on-boot
    https://www.rabbitmq.com/docs/passwords#computing-password-hash

各变量的用途：

=============================  ==============================================================
POSTGRES_PASSWORD              PostgreSQL 超级用户（只在数据卷首次初始化时生效；迁移 Job / postgres-exporter 使用）
DB_PASSWORD_<ROLE>             服务登录角色密码。platform/db/migrate/migrate.sh 在迁移完成后对每个角色执行
                               ``ALTER ROLE … PASSWORD``（迁移文件里建角色时的“密码=角色名”随即失效）
RABBITMQ_USER / _PASSWORD      应用连接 RabbitMQ 的账号
PAYMENT_HMAC_SECRET            支付回调验签密钥（payment-adapter 与 BFF 模拟支付共用）
GRAFANA_ADMIN_PASSWORD         Grafana admin 密码
LOADTEST_KEY                   APISIX 压测消费者（key-auth）的密钥，k6 用 x-loadtest-key 头携带
REPLICATION_PASSWORD           PostgreSQL 流复制角色 replicator（compose 的 Patroni 集群；K8S 由 CloudNativePG 用证书认证）
PATRONI_RESTAPI_PASSWORD       Patroni REST API 写操作（switchover / restart）的 Basic 认证密码
REDIS_PASSWORD                 Redis Cluster 的 requirepass / masterauth（客户端、redis_exporter、APISIX 共用）
RABBITMQ_ERLANG_COOKIE         RabbitMQ 集群节点间（Erlang 分布式）认证 cookie，3 个节点必须相同
                               https://www.rabbitmq.com/docs/clustering#erlang-cookie
=============================  ==============================================================

密码只用 ``secrets.token_hex``（[0-9a-f]），可以直接拼进 DSN / AMQP URL 而无需 URL 编码。
https://docs.python.org/3/library/secrets.html

生产环境不要用本脚本：见 docs/secrets.md（External Secrets Operator / Vault 的做法）。
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import secrets
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENV_FILE = ROOT / "deploy" / "compose" / ".env"
RABBIT_USERS = ROOT / "deploy" / "compose" / "rabbitmq" / "users.local.json"

# 与迁移中创建的 LOGIN 角色一一对应：platform/db/migrations/0001.1、0012.1、0014.1、0015、0027（登录角色由平台统一创建）
DB_ROLES = (
        "order_svc",
        "inventory_svc",
        "pricing_svc",
        "notification_svc",
        "bff_reader",
        "analyst_ro",
        "payment_svc",
        "recommendation_svc",
        "analytics_svc",
        "postgres_exporter",  # 0015：监控专用角色（pg_monitor）
        "maintenance_svc",  # 0027：平台维护进程（platform/db/maintenance），只能执行 ops.run_retention
)


def wanted() -> dict[str, str]:
        """全部变量及其“新值”（只在缺失或 --rotate 时使用）。"""
        v = {"POSTGRES_PASSWORD": secrets.token_hex(16)}
        v |= {f"DB_PASSWORD_{r.upper()}": secrets.token_hex(16) for r in DB_ROLES}
        v |= {
                "RABBITMQ_USER": "simple",
                "RABBITMQ_PASSWORD": secrets.token_hex(16),
                "PAYMENT_HMAC_SECRET": secrets.token_hex(32),
                "GRAFANA_ADMIN_PASSWORD": secrets.token_hex(12),
                "LOADTEST_KEY": "lt-" + secrets.token_hex(16),
                "REPLICATION_PASSWORD": secrets.token_hex(16),
                "PATRONI_RESTAPI_PASSWORD": secrets.token_hex(16),
                "REDIS_PASSWORD": secrets.token_hex(16),
                "RABBITMQ_ERLANG_COOKIE": secrets.token_hex(24).upper(),
        }
        return v


def read_env(path: Path) -> dict[str, str]:
        """读取 KEY=VALUE 格式（忽略空行与 # 注释），与 Compose / kubectl --from-env-file 的子集兼容。"""
        out: dict[str, str] = {}
        if path.exists():
                for line in path.read_text().splitlines():
                        line = line.strip()
                        if line and not line.startswith("#") and "=" in line:
                                k, _, val = line.partition("=")
                                out[k.strip()] = val.strip()
        return out


def rabbit_hash(password: str) -> str:
        """rabbit_password_hashing_sha256：base64(salt(4 字节) + sha256(salt + 密码))。"""
        salt = secrets.token_bytes(4)
        return base64.b64encode(salt + hashlib.sha256(salt + password.encode()).digest()).decode()


def write_private(path: Path, text: str) -> None:
        """以 0600 权限原子写入（先写临时文件再 rename），避免其他本地用户读取。"""
        tmp = path.with_suffix(path.suffix + ".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
                f.write(text)
        os.replace(tmp, path)
        # RabbitMQ 容器以 uid 999 运行并只读挂载本文件；0644 让容器内可读（内容只有加盐哈希，没有明文）
        if path == RABBIT_USERS:
                path.chmod(0o644)


def main() -> int:
        ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
        ap.add_argument("--rotate", action="store_true", help="重新生成全部值（覆盖已有 .env）")
        args = ap.parse_args()

        current = {} if args.rotate else read_env(ENV_FILE)
        new = wanted()
        merged = {k: current.get(k) or new[k] for k in new}
        added = [k for k in new if k not in current]

        lines = [
                "# 由 scripts/gen-secrets.py 生成 —— 仅本地开发，已被 .gitignore 忽略，切勿提交。",
                "# Compose 自动读取本文件做变量插值；scripts/k8s-secrets.sh 据此创建 K8S Secret。",
                *(f"{k}={merged[k]}" for k in new),
                "",
        ]
        write_private(ENV_FILE, "\n".join(lines))

        users = {
                "users": [
                        {
                                "name": merged["RABBITMQ_USER"],
                                "password_hash": rabbit_hash(merged["RABBITMQ_PASSWORD"]),
                                "hashing_algorithm": "rabbit_password_hashing_sha256",
                                "tags": ["administrator"],
                        }
                ],
                "permissions": [
                        {
                                "user": merged["RABBITMQ_USER"],
                                "vhost": "/",
                                "configure": ".*",
                                "write": ".*",
                                "read": ".*",
                        }
                ],
        }
        write_private(RABBIT_USERS, json.dumps(users, indent=2) + "\n")

        print(
                f"{ENV_FILE.relative_to(ROOT)}: {'全部重新生成' if args.rotate else ('新增 ' + ', '.join(added) if added else '已存在，保持不变')}"
        )
        print(f"{RABBIT_USERS.relative_to(ROOT)}: 已渲染（用户 {merged['RABBITMQ_USER']}）")
        return 0


if __name__ == "__main__":
        sys.exit(main())
