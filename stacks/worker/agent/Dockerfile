# DSH 0.3.0-rc.4 требует Node ^24.22.3 || >=26.13.1 — не 22.
FROM node:24-bookworm-slim

ENV PYTHONUNBUFFERED=1 \
    NODE_OPTIONS=--max-old-space-size=384

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 git tar ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Версия закреплена осознанно: обновление DSH меняет поведение headless-режима.
ARG DSH_VERSION=0.3.0-rc.4
# Прокси нужны только при сборке за прокси; в образ не попадают.
ARG HTTP_PROXY
ARG HTTPS_PROXY
ARG NO_PROXY
ARG http_proxy
ARG https_proxy
ARG no_proxy
RUN npm install -g "@deepseek-ai/dsh@${DSH_VERSION}" \
    --no-audit --no-fund --fetch-retries=5 --fetch-timeout=120000 \
    && npm cache clean --force

RUN useradd -u 10001 -m -s /bin/bash agent \
    && mkdir -p /app /home/agent/.dsh \
    && chown -R 10001:10001 /app /home/agent

COPY entrypoint.sh /app/entrypoint.sh
COPY runner.py /app/runner.py
RUN chmod 755 /app/entrypoint.sh /app/runner.py

ENV HOME=/home/agent \
    DSH_HOME=/home/agent/.dsh

USER 10001
WORKDIR /app
ENTRYPOINT ["/app/entrypoint.sh"]
