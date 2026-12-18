<!-- Generated from site/src/pages/docs/jobs/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Background jobs

Slow work belongs off the request path. Norsa keeps a job queue in the project database itself, so it rides on the SQLite or Postgres you already run: no Redis, no broker, and jobs survive restarts.

## The table

The first `ns jobs:work` or `ns jobs:list` creates `norsa_jobs` (`id, queue, payload, state, attempts, run_at, locked_until, last_error, created_at`). Enqueue from ordinary project SQL:

```
INSERT INTO norsa_jobs (id, queue, payload, state, attempts, run_at, created_at)
VALUES ($1, 'default', $2, 'pending', 0, $3, $3)
```

`id` is any unique text, `payload` is a JSON object, and `run_at`/`created_at` are milliseconds since the epoch (`run_at` in the future delays the job).

## Payloads

- Type — Fields — Runs

- mail — to, subject, body, html? — Sends an email with the MAIL_* settings (see [Mail](/docs/mail) ).
- sql — statement, params? — Runs one SQL statement with protocol parameters.
- http — url, method?, body? — Calls a URL (GET, or POST with a body); a 4xx/5xx answer fails the attempt.

```
{"type": "mail", "to": "you@example.com", "subject": "Receipt", "body": "Thanks!"}
{"type": "sql", "statement": "DELETE FROM sessions WHERE expires_at < $1", "params": [1766000000000]}
{"type": "http", "url": "https://hooks.example.com/norsa", "method": "POST", "body": "{\"event\":\"order\"}"}
```

An unknown `type` fails the attempt like any other error, so a typo shows up in `last_error` instead of vanishing.

## The worker

```
ns jobs:work             # drain the default queue forever
ns jobs:work --once      # run what is pending, then exit
ns jobs:work --queue email
ns jobs:list             # newest 50 jobs with state and last error
ns jobs:retry <id>  # requeue a failed or finished job
```

A worker claims a job atomically (`UPDATE … RETURNING`), so several workers can share one queue without double-running. A claimed job is invisible for five minutes; if the worker crashes, the job comes back when the lock expires. Failures retry with exponential backoff (1 s doubling, capped at an hour) up to five attempts, then the job is marked `failed` and keeps its `last_error` for inspection in `ns db:studio`.

## Recurring jobs (cron)

Recurring entries live in `norsa_jobs_schedule`. On every tick the worker enqueues each entry whose five-field cron expression matches the current minute and that has not run in it yet, as an ordinary job: retries, locking and `jobs:list` apply unchanged. A minute missed while no worker ran is skipped, like classic cron.

```
ns jobs:schedule list
ns jobs:schedule add --name daily-cleanup --cron "0 3 * * *" \
  --payload '{"type":"sql","statement":"DELETE FROM norsa_jobs WHERE state = '"'"'done'"'"'"}'
ns jobs:schedule remove --name daily-cleanup
```

Fields are `minute hour day-of-month month day-of-week`, each accepting `*`, numbers, ranges (`30-40`), lists (`0,18,36`) and steps (`*/5`). As in cron, when both day fields are restricted either may match.

## Running it under systemd

Run `ns jobs:work` from your project root as a service (or from cron with `--once`). It needs the same `.env` the app uses for database and mail settings.

[← Mail](/docs/mail) [Database & auth →](/docs/database)
