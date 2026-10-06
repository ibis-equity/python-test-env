# Resolve dependencies separately so application edits can reuse the wheel-build layer.
FROM python:3.12-slim AS dependencies

ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1
WORKDIR /build
COPY requirements.txt .
RUN python -m pip wheel --wheel-dir /wheels -r requirements.txt

FROM python:3.12-slim AS runtime

# No bytecode writes on a read-only filesystem; IRSA still works with EC2 metadata disabled.
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    AWS_EC2_METADATA_DISABLED=true \
    HOME=/tmp
WORKDIR /app
COPY --from=dependencies /wheels /wheels
COPY requirements.txt .
# Install from built wheels without network resolution and create a fixed Kubernetes-compatible UID.
RUN python -m pip install --no-cache-dir --no-index --find-links=/wheels -r requirements.txt \
    && rm -rf /wheels \
    && groupadd --gid 10001 warehouse \
    && useradd --uid 10001 --gid warehouse --no-create-home warehouse
COPY main.py .
COPY warehouse ./warehouse
COPY sql ./sql
COPY lambda ./lambda
# Include offline tests so CI can exercise the exact image later published to the registry.
COPY tests ./tests
USER 10001:10001
# Jobs override CMD with CLI arguments; this is a finite operator container, not a server.
ENTRYPOINT ["python", "/app/main.py"]
CMD ["--help"]
