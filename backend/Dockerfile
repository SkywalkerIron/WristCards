FROM python:3.12-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64 AS packages
WORKDIR /build
COPY . /build/
RUN if ls wheels/*.whl >/dev/null 2>&1; then export PIP_NO_INDEX=1 PIP_FIND_LINKS=/build/wheels; fi; \
    pip install --disable-pip-version-check --no-cache-dir --target /opt/runtime -r requirements.txt

FROM python:3.12-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64 AS bridge
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/opt/runtime WC_DATA=/data HOME=/tmp
COPY --from=packages /opt/runtime /opt/runtime
WORKDIR /srv
COPY --chown=10001:10001 app /srv/app
COPY --chown=10001:10001 migrations /srv/migrations
RUN mkdir /data && chown 10001:10001 /data
USER 10001:10001
EXPOSE 8765
HEALTHCHECK --interval=30s --timeout=10s --start-period=90s --retries=3 CMD ["python","-c","import urllib.request; urllib.request.urlopen('http://127.0.0.1:8765/health',timeout=5).close()"]
CMD ["python","-m","app.serve"]
