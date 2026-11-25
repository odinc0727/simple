# =============================================================================
# notification（Python 3.15）
# 构建上下文：services/notification
# 官方镜像：https://hub.docker.com/_/python （tag 3.15.2-slim-trixie）
# =============================================================================
FROM python:3.15.2-slim-trixie
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /app
COPY requirements.txt .
RUN pip install -r requirements.txt && useradd --system --uid 10001 app
COPY notification ./notification
USER app
EXPOSE 8080
# 直接以 PID 1 运行 Python，SIGTERM 由 asyncio 信号处理器接收（优雅停机）
CMD ["python", "-m", "notification.main"]
