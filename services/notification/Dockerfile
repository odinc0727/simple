# =============================================================================
# notification（Python 3.15）
# 构建上下文：services/notification
# 官方镜像：https://hub.docker.com/_/python （tag 3.15.2-slim-trixie）
# =============================================================================
# 阶段：base（依赖）→ test（单测，docker build --target test，services/notification/ci.sh test）→ 运行镜像（最后一个阶段）
FROM python:3.15.2-slim-trixie AS base
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /app
COPY requirements.txt .
RUN pip install -r requirements.txt && useradd --system --uid 10001 app
COPY notification ./notification

# 单测与生产依赖完全一致（同一层 pip install）；测试代码不进运行镜像
FROM base AS test
COPY tests ./tests
RUN python -m unittest discover -s tests -v

FROM base
USER app
EXPOSE 8080
# 直接以 PID 1 运行 Python，SIGTERM 由 asyncio 信号处理器接收（优雅停机）
CMD ["python", "-m", "notification.main"]
