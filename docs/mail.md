<!-- Generated from site/src/pages/docs/mail/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Mail

Norsa sends email over SMTP. Settings live in `MAIL_*` variables (exported or in `.env`), the same way `DB_*` configures the database, and `ns mail:test` exercises them.

## Configure

```
ns init mail
```

Writes the mail block into `.env` with local-development defaults. Existing values are updated in place; other lines are untouched.

```
# .env
MAIL_HOST=127.0.0.1
MAIL_PORT=25
MAIL_ENCRYPTION=none
MAIL_FROM=Norsa <norsa@localhost>
```

## Settings

- Variable — Default — Meaning

- MAIL_HOST — 127.0.0.1 — SMTP server address.
- MAIL_PORT — follows encryption — Port; defaults follow the encryption. SMTP: 25 none, 587 starttls, 465 tls. IMAP: 143 none/starttls, 993 tls.
- MAIL_IMAP_PORT — MAIL_PORT — IMAP port for ns mail:read ; overrides MAIL_PORT , then the encryption default.
- MAIL_ENCRYPTION — none — none , starttls , or tls (implicit).
- MAIL_USERNAME — — — AUTH PLAIN user, when the server requires one.
- MAIL_PASSWORD — — — AUTH PLAIN password.
- MAIL_FROM — Norsa <norsa@localhost> — Default sender; the domain also names the EHLO host.
- MAIL_INSECURE — — — 1 skips TLS certificate checks (local self-signed servers).

An exported variable wins over `.env`, like every other Norsa setting.

## Send a test

```
ns mail:test
ns mail:test --to you@example.com
ns mail:test --to you@example.com --subject "Hello" --body "It works."
```

Without `--to` it sends to `admin@localhost`. The message is plain text with a proper `From`, `To`, `Subject`, `Date`, and `Message-ID`.

## Send from a page

```
<norsa:script>
  fn subscribe() {
    mail("owner@example.com", "New subscriber", "Someone joined.");
  }
</norsa:script>

<button onclick={subscribe}>Subscribe</button>
```

`mail(to, subject, body, html?)` runs from a page script and posts to `/_norsa/mail`, which the server answers with the same CSRF check as form actions. Like `query()`, only calls written in the project's sources are accepted: the server scans `src/` for `mail(...)` calls, literal arguments must match exactly, and non-literals match anything. The recipient must be a string literal, so the browser can never pick an arbitrary address.

## Read mail (IMAP)

```
ns mail:read                       # newest 10 in INBOX
ns mail:read --folder "Junk Mail"   # any folder
ns mail:read --folders             # list folders
ns mail:read --show 42             # print one whole message
```

Reads over IMAP from the same `MAIL_HOST`, `MAIL_ENCRYPTION`, `MAIL_USERNAME` and `MAIL_PASSWORD`. The port comes from `MAIL_IMAP_PORT` when set, otherwise `MAIL_PORT`, then the encryption default (143 for `none`/`starttls`, 993 for `tls` implicit). Servers usually refuse a plaintext login, so set `MAIL_ENCRYPTION=starttls` (or `tls` for port 993) - and `MAIL_INSECURE=1` for a self-signed local server. In project code, `src/imap.zig` exposes the same client: `listFolders`, `select`, `searchAll` and `fetch`.

## Attachments

```
ns mail:test --to you@example.com --attach ./invoice.pdf
```

In project code, pass them with the message: a message with attachments becomes `multipart/mixed`, each file base64-encoded with its filename and content type. The text/HTML body rides as the first part, so clients show the message with the files beside it.

```
mail.send(io, allocator, settings, .{
    .to = &.{"you@example.com"},
    .subject = "Your invoice",
    .text = "Attached.",
    .attachments = &.{.{ .filename = "invoice.pdf", .content_type = "application/pdf", .data = bytes }},
});
```

## Local development

A local mail server such as [Stalwart](https://stalw.art) on `127.0.0.1` needs no credentials on port 25. For authenticated submission, point `MAIL_PORT` at 587 (`starttls`) or 465 (`tls`) and set `MAIL_USERNAME` and `MAIL_PASSWORD`.

```
# .env for a local Stalwart on the submission port
MAIL_HOST=127.0.0.1
MAIL_PORT=587
MAIL_ENCRYPTION=starttls
MAIL_USERNAME=admin@localhost
MAIL_PASSWORD=secret
MAIL_INSECURE=1
```

Locally delivered mail often lands in Junk: SPF, DKIM, and DMARC have nothing to validate for a made-up local domain. That is the receiving server's spam policy, not a send failure.

[← Database & auth](/docs/database) [Production →](/docs/production)
