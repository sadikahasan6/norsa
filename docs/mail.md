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
- MAIL_PORT — 25 · 587 · 465 — Port; defaults follow the encryption (25 none, 587 starttls, 465 tls).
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
