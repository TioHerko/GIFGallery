import hashlib
import secrets
from datetime import timedelta
from pathlib import PurePosixPath

from nanoid import generate

from django.conf import settings
from django.db import models
from django.urls import reverse
from django.utils import timezone

NANOID_LENGTH = 12


def generate_nanoid():
    return generate(size=NANOID_LENGTH)


class Tag(models.Model):
    name = models.CharField(max_length=100, unique=True)
    slug = models.SlugField(max_length=100, unique=True)

    class Meta:
        ordering = ["name"]

    def __str__(self):
        return self.name


class Gif(models.Model):
    id = models.CharField(
        primary_key=True, max_length=12, default=generate_nanoid, editable=False
    )
    owner = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.CASCADE,
        related_name="gifs",
        null=True,
        blank=True,
    )
    title = models.CharField(max_length=200)
    file = models.FileField(upload_to="gifs/")
    thumbnail = models.FileField(upload_to="thumbnails/", blank=True)
    tags = models.ManyToManyField(Tag, blank=True, related_name="gifs")
    copy_count = models.PositiveIntegerField(default=0)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        ordering = ["-created_at"]

    def __str__(self):
        return self.title

    @staticmethod
    def _ext(name):
        return PurePosixPath(name).suffix.lower().lstrip(".") or "gif"

    @property
    def file_ext(self):
        """The stored file's extension without the dot: ``gif``, or ``jpg`` /
        ``png`` for re-encoded still images."""
        return self._ext(self.file.name)

    @property
    def thumbnail_ext(self):
        """The thumbnail's extension; thumbnails share their source's format,
        so without one this is the file's."""
        if self.thumbnail and self.thumbnail.name:
            return self._ext(self.thumbnail.name)
        return self.file_ext

    def get_file_url(self):
        """Canonical public URL of the file, ending in its real extension."""
        return reverse("gallery:serve_gif", args=[self.id, self.file_ext])

    def get_thumbnail_url(self):
        return reverse("gallery:serve_thumbnail", args=[self.id, self.thumbnail_ext])


class APIToken(models.Model):
    user = models.ForeignKey(
        settings.AUTH_USER_MODEL, on_delete=models.CASCADE, related_name="api_tokens"
    )
    name = models.CharField(max_length=100)
    token_hash = models.CharField(max_length=64, unique=True)
    created_at = models.DateTimeField(auto_now_add=True)
    expires_at = models.DateTimeField(null=True, blank=True)

    def __str__(self):
        return f"{self.name} ({self.user})"

    @classmethod
    def hash_token(cls, raw_token):
        return hashlib.sha256(raw_token.encode()).hexdigest()

    @classmethod
    def create_token(cls, user, name="default"):
        raw_token = secrets.token_urlsafe(32)
        ttl_days = settings.API_TOKEN_TTL_DAYS
        expires_at = (
            timezone.now() + timedelta(days=ttl_days) if ttl_days > 0 else None
        )
        token = cls.objects.create(
            user=user,
            name=name,
            token_hash=cls.hash_token(raw_token),
            expires_at=expires_at,
        )
        return token, raw_token

    @property
    def is_expired(self):
        return self.expires_at is not None and self.expires_at <= timezone.now()
