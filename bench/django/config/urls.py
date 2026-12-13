from django.urls import path

from . import views

urlpatterns = [
    path("plaintext", views.plaintext),
    path("html", views.html),
]
