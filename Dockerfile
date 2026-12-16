# syntax=docker/dockerfile:1

# GIF Gallery — Django application container.
#
# Runs on GraalPy (GraalVM's Python 3.13 implementation) on Debian trixie.
# A builder stage installs GraalPy, a C/Rust toolchain and Poetry, exports the
# locked dependencies and builds them into a GraalPy venv with GraalPy's pip
# (PyPI has CPython wheels for the native packages, which GraalPy cannot load,
# so most compile from source). The runtime
# stage copies GraalPy and the venv, collects static files, and serves the
# app over ASGI with uvicorn. Persistent data (SQLite DB + uploaded GIFs) is
# expected on a mounted volume via DJANGO_DB_PATH / DJANGO_MEDIA_ROOT.

ARG GRAALPY_VERSION=25.6.5
ARG GRAALPY_PYTHON=3.13

# ---------------------------------------------------------------------------
# GraalPy: the release tarball for the target architecture, checksum-verified.
FROM debian:trixie-slim AS graalpy
ARG GRAALPY_VERSION
ARG GRAALPY_PYTHON
ARG TARGETARCH
RUN apt update && apt -y install --no-install-recommends ca-certificates curl \
    && case "$TARGETARCH" in \
         amd64) arch=amd64; sha=9c9d68730d4e6de5f5e96acddab6f0625b6534026a128ee72a1d5cfe59621520 ;; \
         arm64) arch=aarch64; sha=82e8f3c8ecfe5d15e47bda0673429418419629afff2d6b49a6a57bd063dbc2d5 ;; \
         *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
       esac \
    && tarball="graalpy${GRAALPY_PYTHON}-community-${GRAALPY_VERSION}-linux-${arch}.tar.gz" \
    && curl -fsSLo /tmp/graalpy.tar.gz \
       "https://github.com/oracle/graalpython/releases/download/graal-${GRAALPY_VERSION}/${tarball}" \
    && echo "${sha}  /tmp/graalpy.tar.gz" | sha256sum -c - \
    && mkdir /opt/graalpy \
    && tar -xzf /tmp/graalpy.tar.gz -C /opt/graalpy --strip-components=1 \
    && rm /tmp/graalpy.tar.gz

# ---------------------------------------------------------------------------
# Builder: compile the locked dependencies into /app/.venv with GraalPy.
FROM debian:trixie-slim AS builder

# Poetry runs on Debian's CPython in its own venv under /opt/poetry, so its
# own dependencies (cryptography etc.) never need building for GraalPy. It
# only exports the lockfile: Poetry installs CPython-only (cp313) wheels into
# a GraalPy venv, which GraalPy cannot load. GraalPy's own pip picks the
# right wheel tags and applies GraalPy's patches for packages that need them.
ENV POETRY_HOME=/opt/poetry \
    POETRY_NO_INTERACTION=1

# Toolchain for the native dependencies: C compiler and autotools (uvloop's
# bundled libuv, httptools, pyyaml, websockets), JPEG/zlib headers (Pillow),
# and Rust (watchfiles).
RUN apt update && apt -y install --no-install-recommends \
    build-essential pkg-config autoconf automake libtool \
    libjpeg-dev zlib1g-dev cargo rustc \
    python3 python3-venv ca-certificates

COPY --from=graalpy /opt/graalpy /opt/graalpy

# Pinned to the version the lockfile was generated with.
RUN python3 -m venv "$POETRY_HOME" \
    && "$POETRY_HOME/bin/pip" install --no-cache-dir \
       poetry==2.4.1 poetry-plugin-export==1.10.2

WORKDIR /app

# Export the locked main dependencies with hashes (a lockfile out of date with
# pyproject.toml fails the export), then install exactly those with GraalPy's
# pip. --no-deps because the export is already the full resolved set. The
# project itself is never installed (package-mode = false).
# uvloop is dropped (its requirement line plus indented --hash lines): it
# calls PyOS_BeforeFork/PyOS_AfterFork_*, which GraalPy's C API lacks, so it
# can't compile. uvicorn's default --loop auto falls back to asyncio.
RUN --mount=type=cache,target=/root/.cache/pip \
    --mount=type=bind,source=poetry.lock,target=poetry.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    "$POETRY_HOME/bin/poetry" export --only main -f requirements.txt -o /tmp/all.txt \
    && awk '/^[^ ]/ { skip = /^uvloop==/ } !skip' /tmp/all.txt > /tmp/requirements.txt \
    && /opt/graalpy/bin/graalpy -m venv /app/.venv \
    && /app/.venv/bin/pip install --no-deps --require-hashes -r /tmp/requirements.txt

# ---------------------------------------------------------------------------
# Runtime.
FROM debian:trixie-slim

# Keep the venv on PATH so `uvicorn`/`python` resolve to GraalPy, and never
# buffer stdout/stderr so container logs appear immediately.
ENV PATH="/app/.venv/bin:$PATH" \
    PYTHONUNBUFFERED=1

# libjpeg is Pillow's runtime dependency (zlib is already in the base image).
RUN apt update && apt -y install --no-install-recommends \
    gifsicle ffmpeg libjpeg62-turbo ca-certificates \
    && apt -y dist-upgrade \
    && rm -rf /var/lib/apt/lists/*

# The venv's interpreter points at /opt/graalpy, so it keeps the same path.
COPY --from=graalpy /opt/graalpy /opt/graalpy
COPY --from=builder /app/.venv /app/.venv

# Fail the build, not the container start, if a native extension can't load
# (Pillow's _imaging is the one Django needs at startup).
RUN python -c "from PIL import _imaging; import httptools, watchfiles, websockets"

WORKDIR /app

# Copy the application source.
COPY . /app

# Collect static assets into STATIC_ROOT (gif/staticfiles). A throwaway
# SECRET_KEY is fine here — collectstatic touches no secrets.
RUN DJANGO_SECRET_KEY=build-only-not-a-real-secret-0123456789abcdefghijklmnop \
    python gif/manage.py collectstatic --noinput

# Persistent data lives here by default; mount a volume to keep it.
ENV DJANGO_DB_PATH=/data/db.sqlite3 \
    DJANGO_MEDIA_ROOT=/data/media
RUN mkdir -p /data/media
VOLUME ["/data"]

# Run as a non-root user that owns the data directory.
RUN useradd --create-home --uid 10001 app \
    && chown -R app:app /app /data
USER app

EXPOSE 8000

# Apply migrations, then serve. The database is created on first run if the
# mounted volume is empty. Refuse to start without a real DJANGO_SECRET_KEY —
# the in-repo fallback key is public, and providing one is also what enables
# the app's HTTPS hardening. Generate one with:
#   python3 -c 'import secrets; print(secrets.token_urlsafe(50))'
CMD ["sh", "-c", ": \"${DJANGO_SECRET_KEY:?Set DJANGO_SECRET_KEY to a real secret (see README)}\" && python gif/manage.py migrate --noinput && uvicorn --app-dir gif gif.asgi:application --host 0.0.0.0 --port 8000"]
