<!-- Generated from site/src/pages/docs/devtools/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Development toolbar

Every page served by `ns dev` carries a small dev bar in the bottom-right corner. Click the Norsa leaf — or press `Ctrl+Shift+D` — and a taskbar slides up from the bottom edge with everything about the request being served: timings, routes, components, database state, and logs. Press `Esc` to close it.

## The tabs

- Tab — What it shows

- Request — Method, path, status, the page file that answered, server render time, response size, request and navigation counters, and the Norsa version.
- Timers — Server render time, time to first byte, DOM content loaded, load event, transfer size, navigation type, uptime, and JS heap usage — plus a waterfall timeline of the render phases (routing, page read, component expansion, layout expansion, binding compilation, assembly), each bar positioned by start offset and duration on a shared time axis.
- Routes — The matched route, its page file, and the layout chain — plus, at the bottom, every route in the project as clickable links with a filter box.
- Components — Each component file the render expanded, with use counts ( ×N when a component appears more than once).
- Jobs — Queue counts by state, the newest ten jobs with their last error, and the recurring (cron) entries with their last run. Read from the project database through a dev-only endpoint.
- Database — Connection status with a dot: green when connected, red when the connection failed or no DB_* settings exist. Queries executed in this tab and the last SQL statement, with status and duration. For SQLite the row also shows the file size, re-read on each page load. A Mail section counts mail(...) calls made in this tab, with the last recipient, subject, status and duration.
- Hot reload — Watcher state, poll interval, and counters for polls, reloads, re-renders, and navigations — plus Re-render now and Reload page actions.
- Logs — console.warn and console.error output, uncaught errors, and unhandled promise rejections captured in this tab.

## All available routes

The bottom of the Routes tab lists every route the project defines — each `page.nsn` under `src/pages` with the URL it answers and its source file. Type in the filter box to narrow the list, and click a row to navigate there through the normal client-side router. The route you are currently on is marked, dynamic `[slug]` patterns are tagged dynamic, and protected `+folder` routes are tagged auth.

## Database status dot

The Database tab carries the connection state at a glance in two places: a dot next to the Status row inside the tab, and a small floating dot in the top-right corner of the tab button itself, like a notification badge. Green means the database answered; red means it errored or is not configured at all. The trigger button in the corner of the page shows a similar dot for the HTTP status of the current document — green for 2xx, blue for 3xx, amber for 4xx, red for 5xx.

## How it works

`ns dev` injects the toolbar and a per-request data object (`window.__norsaDebug`) into the head of every HTML response, including the error page. While rendering, the server records the page file, the layout chain, and every component file the composer expanded; the routes list is built by walking `src/pages` on each response, so a page added while the server runs shows up on the next navigation — no restart needed.

The bar lives outside `<body>` and reads its request fields from the document currently on screen, so client-side navigation keeps the bar open with its counters intact while the route, status, and timings refresh. Counters and captured logs are per browser tab (kept in `sessionStorage`); the reset button at the right of the bar clears them.

## Development only

The toolbar exists only under `ns dev`. Production builds and static sites never contain it or the debug data — check any file in `dist/` or `dist-static/` and there is no toolbar markup to remove. See [Production](/docs/production) for how the built output is served.

[← CLI reference](/docs/cli) [Components →](/components)
