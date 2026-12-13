<!-- Generated from site/src/pages/docs/routing/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Routing

Routes come from the filesystem. No route table, no config file, no import graph — add a file and it becomes part of the app.

## Pages and layouts

Every `page.nsn` is a route. A `layout.nsn` in the same folder wraps every page below it, and layouts nest naturally.

src/pages

```
layout.nsn              # wraps every route
page.nsn                # /
error.nsn               # 404 and 401 documents
docs/
  layout.nsn            # wraps /docs/*
  page.nsn              # /docs
  installation/page.nsn # /docs/installation
products/
  [slug]/page.nsn       # /products/anything
```

## Dynamic routes

Name a folder `[slug]` and Norsa injects the matched segment into the page as `slug`. The same page handles every matching URL.

```
<norsa:head>
  <title>Product: {slug}</title>
</norsa:head>

<h1>Product {slug}</h1>
```

## Protected routes

Prefix a folder with `+`. The server checks the session before the page renders; anonymous visitors receive the project's 401 error page. With `ns init auth`, that error page also redirects them to `/auth`.

```
src/pages/+dashboard/page.nsn   # signed-in users only
```

Pages can read the resolved identity from `norsa.signedIn` and `norsa.user.name`, plus `norsa.version` for the framework version that rendered the page. No client-side auth guard is needed.

## Not found and errors

`src/pages/error.nsn` is rendered for 404 and 401 responses. It receives `page.status`, `page.error.message`, and `page.url`, so you can style one polished error document for the whole app. `ns build` also writes a filled `dist/404.html` for static hosts.

Tip: navigation between internal links is handled by the Norsa runtime, so active link styles update without a full reload.
