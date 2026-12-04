# Мост Kuma → Bark: чистый stdlib, поэтому alpine достаточно.
FROM python:3.12-alpine

WORKDIR /app
ENV PYTHONUNBUFFERED=1

COPY --chown=65534:65534 app.py ./

USER 65534:65534
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD python -c "import sys,urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/healthz', timeout=4).status==200 else 1)"

CMD ["python", "app.py"]
