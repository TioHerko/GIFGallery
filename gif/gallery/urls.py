from django.urls import path, re_path

from . import views

app_name = "gallery"

urlpatterns = [
    path("", views.gallery_view, name="gallery"),
    path("gif/<str:gif_id>/", views.embed_gif, name="embed_gif"),
    # Files are served under their real extension (.gif, .jpg, .png); any
    # other extension, e.g. a .gif link to a photo from before image URLs
    # carried their type, redirects to the canonical URL.
    re_path(
        r"^gif/(?P<gif_id>[^/.]+)\.(?P<ext>[A-Za-z0-9]+)$",
        views.serve_gif,
        name="serve_gif",
    ),
    re_path(
        r"^thumb/(?P<gif_id>[^/.]+)\.(?P<ext>[A-Za-z0-9]+)$",
        views.serve_thumbnail,
        name="serve_thumbnail",
    ),
    path("gif/<str:gif_id>/tags/", views.tag_gif_view, name="tag_gif"),
    path("gif/<str:gif_id>/rename/", views.rename_gif_view, name="rename_gif"),
    path("gif/<str:gif_id>/copy/", views.copy_gif_view, name="copy_gif"),
    path("gif/<str:gif_id>/delete/", views.delete_gif_view, name="delete_gif"),
    path("upload/", views.upload_view, name="upload"),
    path("settings/", views.settings_view, name="settings"),
    path("settings/password/", views.change_password_view, name="change_password"),
    path("settings/tokens/create/", views.create_token_view, name="create_token"),
    path("settings/users/create/", views.create_user_view, name="create_user"),
    path(
        "settings/tokens/<int:token_id>/delete/",
        views.delete_token_view,
        name="delete_token",
    ),
    path("api/gifs/", views.api_list_gifs, name="api_list_gifs"),
    path("api/config/", views.api_config, name="api_config"),
]
