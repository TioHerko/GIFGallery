# GIF Gallery

Multi-user Django app for hosting, tagging, and sharing GIFs.

## Project structure

```
gif/                    # repo root
  pyproject.toml        # Poetry-managed, deps: django, nanoid, uvicorn
  nginx.conf.example    # production nginx template
  gif/                  # Django root (contains manage.py)
    gif/                # Django project config (settings, urls, wsgi, asgi)
    gallery/            # main app (models, views, templates, static)
    media/              # uploaded GIF files (gitignored)
    staticfiles/        # collectstatic output (gitignored)
```

## Commands

All commands run from `gif/gif/` (the directory with `manage.py`):

```bash
poetry run uvicorn gif.asgi:application --reload  # dev server (ASGI)
poetry run python manage.py test             # run tests
poetry run python manage.py makemigrations   # after model changes
poetry run python manage.py migrate          # apply migrations
poetry run python manage.py createsuperuser  # create extra accounts (first one comes from /setup/)
poetry run python manage.py collectstatic    # for production
```

## Key design decisions

- **Single Django app** (`gallery`) — no need for multiple apps
- **SQLite** database — single-user, no concurrency concerns
- **Multi-user**: Each user owns their own GIFs via `Gif.owner` FK. Tags are shared globally. The `gallery_view` and `api_list_gifs` views filter by `owner=request.user`; file-serving endpoints (`/gif/<id>.<ext>`, `/thumb/<id>.<ext>`) and the embed page (`/gif/<id>/`) are public (no auth).
- **Nanoid IDs** (12-char) on `Gif` model instead of UUIDs — shorter URLs, uses `nanoid` library
- **Tags**: simple `Tag` model with M2M, not django-taggit — avoids unnecessary dependency
- **Sorting**: `Gif` defaults to `-created_at` (newest first). `gallery_view` accepts `?sort=` from the `GALLERY_SORTS` whitelist (`newest`, `oldest`, `az`, `za`, `most_used`, `least_used`) and remembers the choice in the session; unknown values fall back to newest. Titles sort through `Lower()` (SQLite compares text binary). Usage counts render on the cards only for the two `most_used`/`least_used` sorts. The Swift clients sort the fetched list locally via `GallerySort` (same keys), so `/api/gifs/` takes no `?sort=`.
- **Auth**: Django built-in `LoginView` + `/setup/` signup page. On first run (empty user table) `/login/` redirects to `/setup/`, which creates the first account as a superuser and logs in; subsequent signups via `/setup/` create regular users. No separate signup view. Extra superuser accounts via `manage.py createsuperuser`
- **File serving** (`/gif/<id>.<ext>`, `/thumb/<id>.<ext>`): public (no auth), returns `Cache-Control: public, max-age=31536000, immutable`. `<ext>` is the stored file's real extension (`gif`, or `jpg`/`png` for still images); build URLs with `Gif.get_file_url()` / `get_thumbnail_url()`. A request with any other extension (e.g. a `.gif` link to a photo shared before URLs carried the type) gets a 301 to the canonical URL.
- **Production hardening is gated on `DJANGO_SECRET_KEY`**: setting it enables Secure cookies, HSTS, and `SECURE_PROXY_SSL_HEADER`; without it the app runs in dev mode with a public fallback key. The Docker container refuses to start without it.
- **Uploads are validated**: GIF magic bytes + `GIF_MAX_UPLOAD_BYTES` size cap, enforced in `upload_view`
- **Static image uploads** (heif/heic/png/jpg/webp): `upload_view` sniffs them by magic bytes and re-encodes them (`gallery/images.py`) — canvases over `IMAGE_MAX_PIXELS` (default 64M) refused from the header before decoding, EXIF orientation applied and other EXIF stripped, color converted to sRGB through the embedded ICC profile (Display P3, Adobe RGB, CMYK, …) and stored untagged, longest side capped at `IMAGE_MAX_DIMENSION` (default 1536, never upscaled), stored as PNG when the alpha channel carries real data, otherwise as an 85% JPEG, and automatically tagged `image`. They are served at `/gif/<id>.jpg` / `.png` with the matching content type, and their thumbnails (`/thumb/<id>.jpg` / `.png`) are in the same format, not GIFs; animated images are rejected. HEIF decoding requires the `pillow-heif` package, which needs libheif >= 1.23.7: newer than Debian trixie's, so the Dockerfile's builder compiles libheif + libde265 (decode-only) from pinned, checksum-verified tarballs and the runtime stage copies the two shared libraries. Pillow is also compiled from source there, so the builder needs `liblcms2-dev` (ImageCms, used for the sRGB conversion) and `libwebp-dev`; the image build fails if any of these codecs is missing.
- **Video uploads** (mp4/mov/mkv): `upload_view` accepts short clips (`VIDEO_MAX_DURATION_SECONDS`, default 10s, surfaced in the upload UI) and transcodes them to GIF with ffmpeg (`gallery/video.py`), preserving source framerate and downscaling to at most `VIDEO_MAX_WIDTH` px wide (default 640; aspect ratio preserved, narrower clips untouched), then runs the result through gifsicle. The movie is written to a temp dir (never MEDIA_ROOT), probed with ffprobe for duration, converted, and deleted — only the produced GIF is stored. ffmpeg/ffprobe calls are bounded by `FFMPEG_TIMEOUT_SECONDS`. Requires the `ffmpeg` package (installed in the Dockerfile; bundles ffprobe).
- **Upload title/tag suggestions are Swift-client-only**: `GIFKit/Suggestions/UploadSuggester.swift` OCRs a few frames (Vision) and reads the filename, then asks the on-device Foundation Models LLM for a title and tags; the upload sheets (macOS, iOS, share extensions) prefill per-file fields via `UploadDetails`, whether files arrive by picker, drag-and-drop (onto the macOS gallery or the upload sheet) or Open With. The server is unchanged — after `/upload/` returns ids (in upload order), the client applies per-file titles/tags with the rename and tags endpoints, best-effort. Requires macOS/iOS 26 with Apple Intelligence; FoundationModels is weak-linked and the fields are hidden where it's unavailable.
- **Messages gets the GIF file, never its URL**: Messages renders any link — even to the embed page with its Open Graph tags — as a link card (filename, "GIF Image · 1.4 MB", domain); only an attached file arrives as the animated GIF. The Swift clients write the full GIF to a temp `<title>.gif` (`GIFKit/System/GIFExport.swift`, swept after a day) and hand that over: the iOS share sheet swaps in the file for the Messages activity only (`GIFActivityItemProvider` in `ShareSheet.swift`; every other target still gets the URL, so Discord keeps unfurling it), both apps have Copy GIF, macOS has Send to Messages… (`NSSharingService` compose), and the iOS Messages extension (`clients/ios/MessagesExtension`, GIF Lobster in the Messages + menu) inserts the file into the draft. There is no macOS Messages extension: on macOS 27, Messages discovers a third-party Mac Catalyst `message-payload-provider` appex (it shows up in Messages' own extension log next to Apple's Image Playground) but never lists it in the + menu. Tested 2026-11-28 with a hand-built appex (ad-hoc and Developer ID), an Xcode-built Catalyst test app, and the real iOS app built for Catalyst — all notarized and stapled, sandboxed, installed in /Applications, enabled with `pluginkit -e use`, in both the iPad and Mac (device family 6) idioms. Untested: a build installed through the App Store or TestFlight for Mac. Building GIFKit for Catalyst also needs its `#if canImport(AppKit)` checks changed to `#if os(macOS)`: AppKit is importable under Catalyst but its API isn't.
- **Bearer-token requests never fall back to session auth** (they're CSRF-exempt, so session fallback would be a CSRF bypass — see `gallery/auth.py`)
- **Async views must resolve `request.user`**: `request.user` is a `SimpleLazyObject` that triggers synchronous DB access when resolved. In async views, use `await request.auser()` or rely on `auth_required` (which sets `request.user = user` for both bearer and session auth). `gallery_view` uses `@login_required` (synchronous) so it manually resolves via `await request.auser()`.
- **CDN assets are version-pinned with SRI hashes** in `base.html`; upgrading requires recomputing the integrity hash
- **Gallery/upload**: requires authentication
- **UI**: DaisyUI v5 + Tailwind CSS v4 via CDN, dark theme (`data-theme="dark"`)
- **No REST API / DRF** — server-rendered templates with minimal vanilla JS

## URL scheme

| URL | Auth | Purpose |
|-----|------|---------|
| `/` | Yes | Gallery with tag filter, search and sort (`?tag=`, `?q=`, `?sort=`) |
| `/api/config/` | Yes | Upload limits (video max duration/width, max bytes, video extensions) as JSON — clients validate before uploading |
| `/gif/<id>/` | No | Embed page (public, Open Graph tags) |
| `/gif/<id>.<ext>` | No | Serve the file under its real extension (`gif`/`jpg`/`png`; others 301 to it; public, cached) |
| `/thumb/<id>.<ext>` | No | Serve thumbnail (same extension rules; falls back to the full file) |
| `/gif/<id>/tags/` | Yes | POST to update tags (JSON response) |
| `/upload/` | Yes | Multi-file upload with drag-drop |
| `/settings/` | Yes | Change password, create/list/delete API tokens |
| `/login/` | No | Login form (redirects to `/setup/` while no account exists) |
| `/setup/` | No | First-run or signup page (first user becomes superuser, subsequent users are regular) |
| `/logout/` | Yes | Logout |
| `/admin/` | Staff | Django admin |
