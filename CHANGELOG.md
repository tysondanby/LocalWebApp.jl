# Changelog

## 0.1.2

- Fixed: `:name` in a route matched `/` and `\` sent as `%2F` and `%5C`, so `/api/run/..%2F..%2Fsecret`
  gave the handler `"../../secret"`. Such requests now get 404. The same holds for `..` hidden in a `*name`.
- `add_job_routes!` also adds `GET prefix`, the list of jobs (`list_jobs`). If an app already has a route
  there, `add_job_routes!` now throws "route added twice".
- `job_status(...; since)` and `?since=n` give only new log lines.
- `JobStore(dir = ...)` keeps finished jobs and their results across restarts.
- `file_response` reads replies above 8 MiB while sending them.

## 0.1.1

- Trigger word "localhost" removed: it matched network-setting requests. No change to the code.

## 0.1.0

First version: routes, JSON and file responses, static files, background jobs, local-only access with an
optional login token for network use. Needs HTTP.jl 2.7 or later.
