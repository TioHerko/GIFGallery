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
# pillow-heif (HEIC/HEIF uploads) needs libheif >= 1.23.7; Debian trixie
# ships 1.19, so the builder compiles libheif and its HEVC decoder from these
# checksum-verified release tarballs.
ARG LIBDE265_VERSION=1.1.3
ARG LIBDE265_SHA256=554228bd17788c99a7e63b37ab5634722190e6e2bf60c1dcb01cef328e133905
ARG LIBHEIF_VERSION=1.23.7
ARG LIBHEIF_SHA256=f7483e818503ea6224c8863e4a56ac02c7089021a98472c811c12aa19faf2475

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
# bundled libuv, httptools, pyyaml, websockets), JPEG/zlib/LittleCMS/WebP
# headers (Pillow: ImageCms converts uploads to sRGB, WebP uploads need
# libwebp), Rust (watchfiles), and cmake + curl (libheif/libde265 for
# pillow-heif).
RUN apt update && apt -y install --no-install-recommends \
    build-essential pkg-config autoconf automake libtool cmake curl \
    libjpeg-dev zlib1g-dev liblcms2-dev libwebp-dev cargo rustc \
    python3 python3-venv ca-certificates

# libheif with libde265 compiled in, decode-only: every encoder and plugin
# loading are off, since uploads are only ever decoded. Installed under
# /usr/local, where pillow-heif's build finds it through pkg-config; the
# runtime stage copies just the two shared libraries.
ARG LIBDE265_VERSION
ARG LIBDE265_SHA256
ARG LIBHEIF_VERSION
ARG LIBHEIF_SHA256
RUN mkdir -p /tmp/heif && cd /tmp/heif \
    && curl -fsSLo libde265.tar.gz \
       "https://github.com/strukturag/libde265/releases/download/v${LIBDE265_VERSION}/libde265-${LIBDE265_VERSION}.tar.gz" \
    && curl -fsSLo libheif.tar.gz \
       "https://github.com/strukturag/libheif/releases/download/v${LIBHEIF_VERSION}/libheif-${LIBHEIF_VERSION}.tar.gz" \
    && printf '%s  libde265.tar.gz\n%s  libheif.tar.gz\n' \
       "$LIBDE265_SHA256" "$LIBHEIF_SHA256" | sha256sum -c - \
    && tar -xzf libde265.tar.gz && tar -xzf libheif.tar.gz \
    && cmake -S "libde265-${LIBDE265_VERSION}" -B build-de265 \
       -DCMAKE_BUILD_TYPE=Release -DENABLE_SDL=OFF -DENABLE_ENCODER=OFF \
    && cmake --build build-de265 -j"$(nproc)" && cmake --install build-de265 \
    && cmake -S "libheif-${LIBHEIF_VERSION}" -B build-heif \
       -DCMAKE_BUILD_TYPE=Release \
       -DENABLE_PLUGIN_LOADING=OFF \
       -DWITH_LIBDE265=ON -DWITH_LIBDE265_PLUGIN=OFF \
       -DWITH_X265=OFF -DWITH_X264=OFF -DWITH_OpenH264_DECODER=OFF \
       -DWITH_AOM_DECODER=OFF -DWITH_AOM_ENCODER=OFF -DWITH_DAV1D=OFF \
       -DWITH_RAV1E=OFF -DWITH_SvtEnc=OFF -DWITH_LIBSHARPYUV=OFF \
       -DWITH_EXAMPLES=OFF -DWITH_GDK_PIXBUF=OFF \
       -DBUILD_TESTING=OFF -DBUILD_DOCUMENTATION=OFF \
    && cmake --build build-heif -j"$(nproc)" && cmake --install build-heif \
    && ldconfig \
    && rm -rf /tmp/heif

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

# Pillow's runtime libraries: libjpeg, LittleCMS and libwebp (zlib is
# already in the base image).
RUN apt update && apt -y install --no-install-recommends \
    gifsicle ffmpeg libjpeg62-turbo liblcms2-2 \
    libwebp7 libwebpmux3 libwebpdemux2 libsharpyuv0 ca-certificates \
    && apt -y dist-upgrade \
    && rm -rf /var/lib/apt/lists/*

# The venv's interpreter points at /opt/graalpy, so it keeps the same path.
COPY --from=graalpy /opt/graalpy /opt/graalpy
COPY --from=builder /app/.venv /app/.venv
# The source-built libheif (with libde265) that pillow-heif links against.
COPY --from=builder /usr/local/lib/libheif.so* /usr/local/lib/libde265.so* /usr/local/lib/
RUN ldconfig

# Fail the build, not the container start, if a native extension can't load
# (Pillow's _imaging and _imagingcms are needed at startup), if Pillow was
# built without a codec uploads rely on, or if pillow-heif came out without
# an HEVC decoder (HEIC uploads would then all fail).
RUN python -c "from PIL import _imaging, _imagingcms; import httptools, watchfiles, websockets" \
    && python -c "from PIL import features; missing = [f for f in ('jpg', 'zlib', 'littlecms2', 'webp') if not features.check(f)]; assert not missing, missing" \
    && python -c "import pillow_heif; assert pillow_heif.libheif_info()['decoders'], pillow_heif.libheif_info()"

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
