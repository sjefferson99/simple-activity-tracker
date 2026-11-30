FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50 AS build

COPY --from=ghcr.io/astral-sh/uv:0.5.11 /uv /uvx /usr/local/bin/

WORKDIR /app

# Dependency layer first (cache-friendly): install deps without the project
# itself, so editing app/ doesn't invalidate this layer.
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY app ./app
COPY alembic ./alembic
COPY alembic.ini ./alembic.ini
RUN uv sync --frozen --no-dev

FROM python:3.13-slim@sha256:7249d5587b78209a006dc4a3b5340678f84ea729239193aa559962cd8c1fce50

# Picks up any OS package security fixes published after this base image was
# built, without waiting for the next official python:3.13-slim release —
# see D4 in docs/SERVER-PRODUCTION-PLAN.md.
RUN apt-get update && apt-get upgrade -y && rm -rf /var/lib/apt/lists/*

# The app runs from /app/.venv and never needs pip at runtime. The base
# image's system pip vendors its own copies of urllib3, msgpack and
# setuptools, which Trivy reports as CVEs; removing it removes them.
RUN python -m pip uninstall -y --root-user-action=ignore pip

RUN useradd --uid 1000 --create-home --shell /usr/sbin/nologin app

COPY --from=build --chown=app:app /app /app
WORKDIR /app
ENV PATH="/app/.venv/bin:$PATH"

# The release version (docs/VERSIONING.md §1), shown in the web footer and
# /api/v1/server-info. container.yml passes it from scripts/release-version.sh;
# a plain local `docker build` leaves it as "dev". Declared late so a new
# version only invalidates these final metadata layers, not the dependency
# install.
ARG APP_VERSION=dev
ENV SAT_BUILD_VERSION=$APP_VERSION

VOLUME /data
EXPOSE 8000

# --start-period covers a slow first start after an upgrade (the pre-migration
# backup and migrations run before the app listens; issue #213). Failed checks
# don't count during it, and the first passing check marks the container
# healthy, so a normal start is no slower. Reanalysis runs in the background
# once serving, so it doesn't need covering.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10m --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/healthz', timeout=3).status == 200 else 1)"

USER app
CMD ["simple-activity-tracker-server", "run"]
