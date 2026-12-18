<!-- Generated from site/src/pages/docs/storage/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Uploads & storage

`upload(file)` stores one file on the server and returns its URL. Files are written under `STORAGE_PATH` and served from `/uploads/<name>` by both the development and the production server, independent of any `dist/` build.

## Configure

```
# .env (all optional)
STORAGE_PATH=storage/uploads   # where files are written
STORAGE_MAX_BYTES=8388608      # 8 MiB per file
STORAGE_MAX_DIMENSION=8000    # largest image edge in pixels
```

## Upload from a page

```
<norsa:script>
  let avatarUrl = "";

  fn saveAvatar() {
    const field = document.getElementById("avatar");
    const file = field && field.files && field.files[0];
    if (!file) return;
    const stored = upload(file);
    avatarUrl = stored.url; // "/uploads/1a2b3c.png"
  }
</norsa:script>

<input id="avatar" type="file" accept="image/*" />
<button type="button" onclick={saveAvatar}>Upload</button>
<img src={avatarUrl} alt="" />
```

`upload(file, fields?)` posts `multipart/form-data` to `POST /_norsa/upload` (same-origin and CSRF checked, like `query()` and `mail()`) and returns `{ key, url, size, type }`. Extra `fields` travel with the file for future server-side use.

## Image metadata

PNG, JPEG, GIF and WebP dimensions are read from the file header (nothing is decoded), checked against `STORAGE_MAX_DIMENSION`, and returned with the upload:

```
const stored = upload(file);
// { key: "f8ab.png", url: "/uploads/f8ab.png", size: 13823,
//   type: "image/png", width: 180, height: 180 }
```

To keep large photos small before they leave the browser, scale them first - `shrinkImage(file, maxSize)` uses a canvas and resolves with a resized PNG:

```
shrinkImage(file, 1024).then((small) => {
  const stored = upload(small);
  avatarUrl = stored.url;
});
```

## What is accepted

- Type — Accepted

- image/png, image/jpeg, image/gif, image/webp — Stored and served inline.
- application/pdf — Stored and served inline.
- SVG and everything else — Refused with 415 : SVG can carry script, so it is never served inline.

The type comes from the file's leading bytes, never from the client's filename or `content-type`, and the stored name is random with an extension chosen from the sniffed type. Files larger than `STORAGE_MAX_BYTES` are refused with `413`.

## Where the files live

By default they are plain files in `storage/uploads/` next to your project - easy to inspect, back up, or copy to a CDN. Add `storage/` to `.gitignore`.

For deployments, switch to any S3-compatible store (AWS S3, MinIO, Cloudflare R2, B2, Spaces). Requests are signed with AWS Signature Version 4, and `/uploads/<name>` keeps working by proxying reads from the bucket, so page URLs never change:

```
# .env
STORAGE_DRIVER=s3
S3_ENDPOINT=http://127.0.0.1:9000   # MinIO locally, or https://s3.amazonaws.com
S3_BUCKET=my-app-uploads
S3_REGION=us-east-1
S3_ACCESS_KEY=...
S3_SECRET_KEY=...
```

The bucket must already exist. For a local test, run `minio server ~/minio-data` and point `S3_ENDPOINT` at it.

[← Jobs](/docs/jobs) [Production →](/docs/production)
