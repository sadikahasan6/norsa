from django.http import HttpResponse
from django.shortcuts import render


def plaintext(request):
    return HttpResponse("Hello, World!")


def html(request):
    items = [f"Item {i}" for i in range(1, 11)]
    return render(request, "list.html", {"items": items})
