FROM node:22-bookworm-slim

ENV PYTHONUNBUFFERED=1 \
    NODE_OPTIONS=--max-old-space-size=384

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 git tar ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Версия закреплена осознанно: обновление DSH меняет поведение headless-режима.
ARG DSH_VERSION=0.3.0-rc.4
RUN npm install -g "@deepseek-ai/dsh@${DSH_VERSION}" \
    && npm cache clean --force

RUN useradd -u 10001 -m -s /bin/bash agent \
    && mkdir -p /app /home/agent/.dsh \
    && chown -R 10001:10001 /app /home/agent

COPY entrypoint.sh /app/entrypoint.sh
RUN chmod 755 /app/entrypoint.sh

ENV HOME=/home/agent \
    DSH_HOME=/home/agent/.dsh

USER 10001
WORKDIR /app
ENTRYPOINT ["/app/entrypoint.sh"]
