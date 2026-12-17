"""Process static image uploads (heif/heic/png/jpg/webp) for web serving.

Uploaded images are never stored as received: they are decoded, rotated per
EXIF orientation, downscaled so the longest side is at most
``IMAGE_MAX_DIMENSION`` pixels (never upscaled), and re-encoded. Images whose
alpha channel carries real data are stored as PNG; everything else becomes a
quality-85 JPEG. Color is normalized to sRGB: images with an embedded RGB or
CMYK ICC profile (e.g. Display P3 from iPhones, Adobe RGB, print CMYK) are
converted through it to sRGB and stored untagged, which every browser, app and
chat client renders the same way. HEIF decoding requires the ``pillow-heif`` package; without
it HEIF uploads are rejected with a clear error instead of crashing.

Declared dimensions are checked against ``IMAGE_MAX_PIXELS`` before any pixel
data is decoded: a few hundred KB of PNG can otherwise expand to gigabytes.
"""

import logging
from io import BytesIO
from pathlib import Path

from django.conf import settings
from PIL import Image, ImageCms, ImageOps

logger = logging.getLogger(__name__)

# Extensions the upload UI and API config advertise for static images.
IMAGE_EXTENSIONS = (".heif", ".heic", ".png", ".jpg", ".jpeg", ".webp")

JPEG_QUALITY = 85

# Stored-file extension -> Content-Type for the serving endpoints. An explicit
# map keeps us independent of the system's mime.types database.
CONTENT_TYPES = {
    ".gif": "image/gif",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
}

# ISO-BMFF ftyp major brands that mark HEIF/HEIC still images. Video
# containers (mp4/mov) use the same ftyp box with different brands, so this
# check must run before video detection.
_HEIF_BRANDS = frozenset({
    b"heic", b"heix", b"hevc", b"hevx",
    b"heim", b"heis", b"hevm", b"hevs",
    b"mif1", b"msf1", b"avis",
})

_heif_registered = False


class ImageConversionError(Exception):
    """An image could not be processed (unreadable, animated, or unsupported).

    The message is safe to show to the uploading user.
    """


def register_heif():
    """Teach Pillow about HEIF, if pillow-heif is installed. Safe to call
    repeatedly; missing the plugin is not fatal, HEIF uploads just fail with
    a clear error."""
    global _heif_registered
    if _heif_registered:
        return
    try:
        from pillow_heif import register_heif_opener

        register_heif_opener()
    except ImportError:
        logger.warning("pillow-heif is not installed; HEIF uploads rejected")
    _heif_registered = True


def looks_like_heif(header):
    """Best-effort sniff for HEIF/HEIC: an ISO-BMFF ``ftyp`` box whose major
    brand is one of the still-image brands."""
    return (
        len(header) >= 12
        and header[4:8] == b"ftyp"
        and header[8:12] in _HEIF_BRANDS
    )


def looks_like_image(header):
    """Magic-byte sniff for PNG, JPEG and WebP. HEIF is detected separately
    (``looks_like_heif``) because its ``ftyp`` box overlaps video containers.
    """
    if header[:8] == b"\x89PNG\r\n\x1a\n":
        return True
    if header[:3] == b"\xff\xd8\xff":
        return True
    if len(header) >= 12 and header[:4] == b"RIFF" and header[8:12] == b"WEBP":
        return True
    return False


def content_type_for(name):
    """Content type for a stored upload filename, by extension."""
    return CONTENT_TYPES.get(Path(name).suffix.lower(), "application/octet-stream")


def file_extension_for(name):
    """Extension (including the dot) of a stored upload filename."""
    return Path(name).suffix.lower() or ".gif"


def _alpha_has_data(im):
    """True if ``im`` has an alpha channel with at least one non-opaque
    pixel. A fully opaque alpha channel (common in exported PNGs) is not
    worth paying PNG's much larger size for."""
    if im.mode == "P":
        if "transparency" not in im.info:
            return False
        im = im.convert("RGBA")
    elif im.mode not in ("RGBA", "LA"):
        return False
    alpha = im.getchannel("A")
    return alpha.getextrema()[0] < 255


_SRGB = ImageCms.createProfile("sRGB")

# Modes whose pixels pair with a GRAY ICC profile; everything else we write
# is RGB (palette images included).
_GRAY_MODES = frozenset({"1", "L", "LA", "I", "I;16", "F"})


def _icc_color_space(icc):
    """The ICC profile's data color space ("RGB", "GRAY", "CMYK", ...), or
    None if the profile can't be parsed."""
    try:
        profile = ImageCms.ImageCmsProfile(BytesIO(icc))
        return profile.profile.xcolor_space.strip()
    except Exception:
        return None


def _to_srgb(im, icc):
    """Convert ``im`` to sRGB through its embedded ICC profile.

    Returns ``(image, icc_to_embed)``. RGB and CMYK images carrying a
    profile come back converted and untagged (untagged means sRGB). If the
    conversion fails, the original profile is kept instead, so the image
    still displays correctly in color-managed viewers. Gray images keep a
    matching gray profile; a profile that doesn't describe the pixels is
    dropped.
    """
    space = _icc_color_space(icc) if icc else None
    if im.mode == "CMYK":
        if space == "CMYK":
            try:
                return ImageCms.profileToProfile(
                    im,
                    ImageCms.ImageCmsProfile(BytesIO(icc)),
                    _SRGB,
                    outputMode="RGB",
                ), None
            except Exception:
                logger.warning("Could not apply CMYK ICC profile; converting naively")
        # Naive CMYK->RGB is the best we can do without a profile.
        return im.convert("RGB"), None
    if space != "RGB" or im.mode in _GRAY_MODES:
        return im, _icc_for_output(im, icc)
    if im.mode not in ("RGB", "RGBA"):
        # Palette (and other) images: expand so the transform sees real
        # pixels; keep transparency.
        has_transparency = im.mode in ("PA", "RGBa") or "transparency" in im.info
        im = im.convert("RGBA" if has_transparency else "RGB")
    try:
        return ImageCms.profileToProfile(
            im,
            ImageCms.ImageCmsProfile(BytesIO(icc)),
            _SRGB,
            renderingIntent=ImageCms.Intent.PERCEPTUAL,
            outputMode=im.mode,
        ), None
    except Exception:
        logger.warning("Could not convert ICC profile to sRGB; keeping it", exc_info=True)
        return im, icc


def _icc_for_output(im, icc):
    """``icc`` if it describes ``im``'s pixel layout, else None. A profile
    that doesn't match the pixels (e.g. a gray profile on RGB data) makes
    browsers render garbage or ignore the image, so it's dropped instead."""
    if not icc:
        return None
    want = "GRAY" if im.mode in _GRAY_MODES else "RGB"
    return icc if _icc_color_space(icc) == want else None


def convert_upload_to_image(uploaded_file):
    """Process a static image upload and return ``(bytes, extension)``.

    Blocking; call from a worker thread. Raises :class:`ImageConversionError`
    if the file cannot be decoded, is animated, or declares more than
    ``settings.IMAGE_MAX_PIXELS`` pixels. The result is at most
    ``settings.IMAGE_MAX_DIMENSION`` pixels on its longest side.
    """
    register_heif()
    try:
        with Image.open(uploaded_file) as im:
            # Image.open only parses headers; refuse oversized canvases
            # before load() decodes them.
            width, height = im.size
            if width * height > settings.IMAGE_MAX_PIXELS:
                raise ImageConversionError(
                    f"image is {width}x{height} pixels; "
                    f"the limit is {settings.IMAGE_MAX_PIXELS} pixels"
                )
            if getattr(im, "n_frames", 1) > 1:
                raise ImageConversionError("animated images are not supported")
            max_dim = settings.IMAGE_MAX_DIMENSION
            # JPEG can decode at 1/2, 1/4 or 1/8 scale; asking for a square
            # bound keeps both sides at or above max_dim, so the LANCZOS
            # resize below still does the final, quality-relevant step.
            # A no-op for every other format.
            im.draft(None, (max_dim, max_dim))
            im.load()
            icc = im.info.get("icc_profile")
            # Downscale first (the bound is square, so orientation doesn't
            # matter) so the rotation below copies the small image, not the
            # full-size one.
            if max(im.size) > max_dim:
                im.thumbnail((max_dim, max_dim), Image.Resampling.LANCZOS)
            # Honor camera rotation so the stored orientation is upright
            # (the output carries no EXIF, so no orientation tag either).
            im = ImageOps.exif_transpose(im)
            # Normalize color after downscaling, so the transform runs on
            # the small image.
            im, icc = _to_srgb(im, icc)
            has_alpha = _alpha_has_data(im)
            out = BytesIO()
            if has_alpha:
                im.save(out, format="PNG", icc_profile=_icc_for_output(im, icc))
                return out.getvalue(), ".png"
            if im.mode not in ("RGB", "L"):
                im = im.convert("RGB")
            im.save(
                out,
                format="JPEG",
                quality=JPEG_QUALITY,
                icc_profile=_icc_for_output(im, icc),
            )
            return out.getvalue(), ".jpg"
    except ImageConversionError:
        raise
    except Exception:
        logger.exception("Failed to process uploaded image %s", uploaded_file.name)
        raise ImageConversionError("not a readable image")