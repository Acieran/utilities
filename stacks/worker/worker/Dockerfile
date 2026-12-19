FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN apt-get update \
    && apt-get install -y --no-install-recommends git rsync ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -u 10001 -m -s /usr/sbin/nologin worker \
    && mkdir -p /state /jobs /repo /app \
    && chown -R 10001:10001 /state /jobs /repo /app

WORKDIR /app
COPY worker.py WORKER.md ./
RUN chmod 644 /app/worker.py /app/WORKER.md

USER 10001
ENTRYPOINT ["python", "-u", "/app/worker.py"]
