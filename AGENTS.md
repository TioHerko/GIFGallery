# GIF Gallery

Multi-user Django app for hosting, tagging, and sharing GIFs.

## Project structure

```
gif/                    # repo root
  pyproject.toml        # Poetry-managed, deps: django, nanoid, uvicorn, aiofiles, pillow, pillow-heif
  Dockerfile            # production container (uvicorn + SQLite on /data volume)
  nginx.conf.example    # production nginx template
  gif/                  # Django root (contains manage.py)
    gif/                # Django project config (settings, urls, wsgi, asgi)
    gallery/            # main app (models, views, templates, static, auth, thumbnails)
    media/              # uploaded GIF files (gitignored)
    staticfiles/        # collectstatic output (gitignored)
  clients/
    GIFKit/             # shared Swift package (API client, models, viewmodel, keychain)
    macos/              # macOS app ("GIF Lobster") — SwiftUI + App Intents
    ios/                # iOS app — SwiftUI + share extension + Messages extension
  .github/workflows/
    docker.yml          # multi-arch Docker build on push to main
    swift.yml           # macOS app build, sign, notarize, DMG on push to main
```

## Commands

All commands run from `gif/gif/` (the directory with `manage.py`):

```bash
poetry run uvicorn gif.asgi:application --reload  # dev server (ASGI)
poetry run python manage.py test                  # run tests
poetry run python manage.py makemigrations        # after model changes
poetry run python manage.py migrate               # apply migrations
poetry run python manage.py createsuperuser       # create extra superuser accounts
poetry run python manage.py collectstatic         # for production
```

Swift client build commands (from `clients/macos/`):
```bash
./build.sh                                    # debug build + ad-hoc sign
./build-release.sh --arch x86_64 --arch arm64 # release build (CI)
```

iOS sideload (from `clients/ios/`):
```bash
export DEVELOPMENT_TEAM=XXXXXXXXXX
./sideload.sh <device-udid>                   # archive + install
```

## Key design decisions

- **Single Django app** (`gallery`) — no need for multiple apps
- **SQLite** database — no concurrency concerns
- **Multi-user**: Each user owns their own GIFs via `Gif.owner` FK. Tags are shared globally. `gallery_view` and `api_list_gifs` filter by `owner=request.user`; file-serving endpoints (`/gif/<id>.<ext>`, `/thumb/<id>.<ext>`) and the embed page (`/gif/<id>/`) are public (no auth).
- **Nanoid IDs** (12-char) on `Gif` model instead of UUIDs — shorter URLs, uses `nanoid` library
- **Tags**: simple `Tag` model with M2M, not django-taggit — avoids unnecessary dependency
- **Sorting**: `gallery_view` accepts `?sort=` from the `GALLERY_SORTS` whitelist in `views.py` (`newest` — the default — `oldest`, `az`, `za`, `most_used`, `least_used`), remembers it in the session (async `session.aget`/`aset`), and ignores unknown values. Titles sort through `Lower()` since SQLite compares text binary; the usage sorts tiebreak on `-created_at`. Cards show `copy_count` only under `most_used`/`least_used`. The Swift clients re-sort the fetched list in `GalleryViewModel` via `GallerySort` (raw values match the server's keys), so sorting there costs no round trip and `/api/gifs/` needs no `?sort=`.
- **Auth**: Django built-in `LoginView` + `/setup/` signup page. On first run (empty user table) `/login/` redirects to `/setup/`, which creates the first account as a superuser and logs in; subsequent signups via `/setup/` create regular users. No separate signup view. Extra superuser accounts via `manage.py createsuperuser`
- **File serving** (`/gif/<id>.<ext>`, `/thumb/<id>.<ext>`): public (no auth), returns `Cache-Control: public, max-age=31536000, immutable`. `<ext>` is the stored file's real extension (`gif`, or `jpg`/`png` for still images); build URLs with `Gif.get_file_url()` / `get_thumbnail_url()`. A request with any other extension (e.g. a `.gif` link to a photo shared before URLs carried the type) gets a 301 to the canonical URL.
- **Production hardening is gated on `DJANGO_SECRET_KEY`**: setting it enables Secure cookies, HSTS, and `SECURE_PROXY_SSL_HEADER`; without it the app runs in dev mode with a public fallback key. The Docker container refuses to start without it.
- **Uploads are validated**: GIF magic bytes + `GIF_MAX_UPLOAD_BYTES` size cap, enforced in `upload_view`
- **Static image uploads** (heif/heic/png/jpg/webp): sniffed by magic bytes and re-encoded (`gallery/images.py`) — canvases over `IMAGE_MAX_PIXELS` (default 64M) refused from the header before decoding, EXIF orientation applied and other EXIF stripped, color converted to sRGB through the embedded ICC profile (Display P3, Adobe RGB, CMYK, …) and stored untagged, longest side capped at `IMAGE_MAX_DIMENSION` (default 1536, never upscaled), and stored as PNG when the alpha channel carries real data, otherwise as an 85% JPEG. Uploads are automatically tagged `image`. They are served at `/gif/<id>.jpg` / `.png`; the response's content type and filename extension follow the stored file. Their thumbnails (`/thumb/<id>.jpg` / `.png`) are in the same format, not GIFs. Animated images are rejected. HEIF decoding requires the `pillow-heif` package, which needs libheif >= 1.23.7: newer than Debian trixie's, so the Dockerfile's builder compiles libheif + libde265 (decode-only) from pinned, checksum-verified tarballs and the runtime stage copies the two shared libraries. Pillow is also compiled from source there, so the builder needs `liblcms2-dev` (ImageCms, used for the sRGB conversion) and `libwebp-dev`; the image build fails if any of these codecs is missing.
- **Upload title/tag suggestions are Swift-client-only**: the clients propose a title and tags per file on-device (Vision OCR of a few frames + filename words, fed to the Foundation Models LLM). The server is unchanged — the client applies per-file titles/tags after `/upload/` via the rename and tags endpoints. See "Swift clients" below.
- **Messages gets the GIF file, never its URL**: Messages renders any link — even to the embed page with its Open Graph tags — as a link card (filename, "GIF Image · 1.4 MB", domain); only an attached file arrives as the animated GIF. The Swift clients write the full GIF to a temp `<title>.gif` (`GIFKit/System/GIFExport.swift`, swept after a day) and hand that over: the iOS share sheet swaps in the file for the Messages activity only (`GIFActivityItemProvider` in `ShareSheet.swift`; every other target still gets the URL, so Discord keeps unfurling it), both apps have Copy GIF, macOS has Send to Messages… (`NSSharingService` compose), and the iOS Messages extension (`clients/ios/MessagesExtension`, GIF Lobster in the Messages + menu) inserts the file into the draft. There is no macOS Messages extension: on macOS 27, Messages discovers a third-party Mac Catalyst `message-payload-provider` appex (it shows up in Messages' own extension log next to Apple's Image Playground) but never lists it in the + menu. Tested 2026-11-28 with a hand-built appex (ad-hoc and Developer ID), an Xcode-built Catalyst test app, and the real iOS app built for Catalyst — all notarized and stapled, sandboxed, installed in /Applications, enabled with `pluginkit -e use`, in both the iPad and Mac (device family 6) idioms. Untested: a build installed through the App Store or TestFlight for Mac. Building GIFKit for Catalyst also needs its `#if canImport(AppKit)` checks changed to `#if os(macOS)`: AppKit is importable under Catalyst but its API isn't.
- **Bearer-token requests never fall back to session auth** (they're CSRF-exempt, so session fallback would be a CSRF bypass — see `gallery/auth.py`)
- **Async views must resolve `request.user`**: `request.user` is a `SimpleLazyObject` that triggers synchronous DB access when resolved. In async views, use `await request.auser()` or rely on `auth_required` (which sets `request.user = user` for both bearer and session auth). `gallery_view` uses `@login_required` (synchronous) so it manually resolves via `await request.auser()`.
- **CDN assets are version-pinned with SRI hashes** in `base.html`; upgrading requires recomputing the integrity hash
- **Gallery/upload**: requires authentication
- **UI**: DaisyUI v5 + Tailwind CSS v4 via CDN, dark theme (`data-theme="dark"`)
- **No REST API / DRF** — server-rendered templates with minimal vanilla JS
- **API tokens**: Created via `/settings/`, stored as SHA-256 hashes in `APIToken` model. Raw token shown once, then never retrievable. Bearer auth via `Authorization: Bearer <token>` header.

## URL scheme

| URL | Auth | Purpose |
|-----|------|---------|
| `/` | Yes | Gallery with tag filter, search and sort (`?tag=`, `?q=`, `?sort=`) |
| `/gif/<id>/` | No | Embed page (public, shows GIF + sharing links) |
| `/gif/<id>.<ext>` | No | Serve the file under its real extension (`gif`/`jpg`/`png`; others 301 to it; public, cached) |
| `/thumb/<id>.<ext>` | No | Serve thumbnail (same extension rules; public, cached; falls back to the full file) |
| `/gif/<id>/tags/` | Yes | POST to update tags (JSON response) |
| `/gif/<id>/rename/` | Yes | POST to rename (JSON response) |
| `/gif/<id>/copy/` | Yes | POST to increment copy counter (JSON response) |
| `/gif/<id>/delete/` | Yes | POST to delete GIF (JSON response) |
| `/upload/` | Yes | Multi-file upload with drag-drop |
| `/settings/` | Yes | Change password, create/list/delete API tokens |
| `/settings/password/` | Yes | POST to change password |
| `/settings/tokens/create/` | Yes | POST to create API token |
| `/settings/tokens/<id>/delete/` | Yes | POST to delete API token |
| `/api/gifs/` | Yes | JSON list of GIFs (used by Swift clients; supports `?tag=` and `?q=`) |
| `/login/` | No | Login form (redirects to `/setup/` while no account exists) |
| `/setup/` | No | First-run or signup page (first user becomes superuser, subsequent users are regular) |
| `/logout/` | Yes | Logout |
| `/admin/` | Staff | Django admin |

## Data models

- **Gif**: Nanoid PK, `owner` FK to User, `title`, `file` (FileField), `thumbnail` (FileField, optional), `tags` M2M to Tag, `copy_count`, `created_at`. Ordered by `-created_at` (newest first).
- **Tag**: Auto-increment PK, `name` (unique), `slug` (unique). Ordered by `name`.
- **APIToken**: Auto-increment PK, `user` FK, `name` (label), `token_hash` (SHA-256, unique), `created_at`. Raw token is never stored.

## Auth architecture

Two auth paths in `gallery/auth.py`:

1. **Bearer token**: `Authorization: Bearer <token>` header → `_get_bearer_user()` hashes the token and looks up `APIToken` → sets `request.user` directly. CSRF-exempt via middleware.

2. **Session auth**: Fallback when no Bearer header → `await request.auser()` → check `is_authenticated`. Sets `request.user = user` to avoid the lazy object trap.

The `auth_required` decorator is used on all async views that need auth. It returns JSON `{"error": "..."}` with 401, not redirects — the Swift clients use the API endpoints exclusively.

The `@login_required` decorator (sync) is used only on `gallery_view` (server-rendered HTML) and `settings_view`/`change_password_view`/`create_token_view`/`delete_token_view` (sync views). It redirects to `/login/` for unauthenticated users.

## Thumbnails

`gallery/thumbnails.py` generates animated GIF thumbnails using Pillow:
- Max width: 320px (scaled proportionally)
- Frame rate halved (every other frame, durations merged)
- 256-color palette quantization for smaller files
- Generated on upload (in `upload_view`) and via `manage.py generate_thumbnails`

## Swift clients

The shared `GIFKit` package provides:
- `APIClient`: All API calls (list, upload, rename, tag, delete, copy). Uses `URLSession` with a large persistent cache.
- `GalleryViewModel`: `@Observable` view model shared by macOS and iOS apps. Holds the `sortOrder` (persisted in the shared defaults suite) and exposes `sortedGIFs`; views iterate that, not `gifs`.
- `GallerySort`: The six sort strategies, with raw values matching the server's `?sort=` keys. Sorting happens locally over the fetched list, so switching order needs no refetch. Named `GallerySort` because Foundation already has a `SortOrder`. `showsUsageCount` drives the count badge on `GIFGridItem`.
- `KeychainStore`: Stores bearer token in the keychain (not UserDefaults). Supports app group sharing.
- `SharedStore`: App group configuration (server URL, token). On macOS, derives the Team ID from the code signature at runtime.
- `GIFIngest`: Validates magic bytes on incoming share-sheet items before upload — GIFs, static images (heif/png/jpg/webp), and supported videos. `UploadMedia.describe` is the shared sniffer; it mirrors the server's classification and checks HEIF before video (both are ISO-BMFF `ftyp` files).
- `UploadSuggester`: Proposes a title and tags for a file being uploaded. OCRs up to six frames (Vision `RecognizeTextRequest`), extracts words from the filename (generated names like `IMG_1234`, `photo-3` or UUIDs are dropped), and asks the on-device Foundation Models LLM for a `@Generable` title + tags, passing existing tag names so it reuses them. Returns nil when the model is unavailable (before macOS/iOS 26, Apple Intelligence off, model downloading), when there's no text to go on, or when the model declines. FoundationModels is weak-linked, so the apps still launch on older OSes. Logs under subsystem `me.herko.gif`, category `suggestions`.
- `UploadDetails` / `UploadItemFields`: Per-file title/tag state and fields for the upload sheets (macOS, iOS, both share extensions). Analyzes files one at a time and only fills fields the user hasn't typed into. Queued ids are tracked apart from field contents, because macOS writes a field's binding back as soon as it takes focus. `APIClient.upload(..., details:)` applies them after the upload — `/upload/` returns ids in upload order — best-effort, so a failed rename never prompts a duplicate upload. The fields are hidden where suggestions are unavailable.
- `GIFExport`: Writes a GIF's bytes to `<temp>/GIFExport/<id>/<title>.gif` (`.jpg`/`.png` for still images, by sniffing the bytes; iOS Copy GIF likewise uses the sniffed pasteboard type) (title sanitized for a filename, id as fallback) for handing to Messages. `GalleryViewModel.exportGIFFile(_:)` downloads the full-size GIF and calls it; `copyGIF(_:)` puts the file (macOS) or the GIF bytes (iOS) on the pasteboard. `MessagesShare` (macOS) opens the Messages compose panel with the file and counts the share once it's sent.

`GIFKit` has a test target (`cd clients/GIFKit && swift test`), run in CI before the macOS build.

The iOS app embeds a Messages extension (`clients/ios/MessagesExtension`, product type `app-extension.messages`, bundle id `me.herko.GIFGallery.MessagesExtension`): a search + tag + grid picker on the shared `GalleryViewModel`; tapping a GIF inserts its file with `MSConversation.insertAttachment` and closes the drawer. It shares the app group (server URL + keychain token) like the share extension, and its 4:3 icon set is the app icon letterboxed on the icon's background colour.

The macOS app includes App Intents (Shortcuts): Find GIFs, Random GIF, Upload GIFs/Images/Videos. The `GIFLobsterIntents.swift` file is duplicated between macOS and iOS (not shared via GIFKit) because App Intents metadata extraction requires the file to be in the app module.
