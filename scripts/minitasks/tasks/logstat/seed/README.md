# logstat

    python3 logstat.py LOGFILE [--since TIMESTAMP] [--until TIMESTAMP] [--status CLASS]

Prints one JSON object on standard output and exits with status 0.

## Log format

One request per line:

    IP - USER [DAY/MON/YEAR:HH:MM:SS ZONE] "METHOD TARGET HTTP/VERSION" STATUS BYTES "REFERER" "USER-AGENT" SECONDS

Example:

    192.0.2.10 - alice [10/Mar/2026:13:58:01 +0000] "POST /login HTTP/1.1" 401 310 "https://example.org/" "Mozilla/5.0 (Macintosh)" 0.045

- `IP` may be IPv4 or IPv6. `USER` is a name or `-`.
- `ZONE` is a UTC offset such as `+0000`, `+0200` or `-0500`. All times are converted to UTC before use.
- `TARGET` is the path, optionally followed by `?` and a query string. The path is the part before `?`.
- `STATUS` is a three-digit number from 100 to 599.
- `BYTES` is a number or `-` (which counts as 0).
- `REFERER` and `USER-AGENT` are quoted and may contain spaces.
- `SECONDS` is the response time, a decimal number such as `0.045`.

Empty lines are ignored. Any other line that does not match the format (missing fields, impossible date, status that is
not a number in 100-599, ...) is a malformed line: it is counted in `malformed` and otherwise ignored.

## Options

- `--since TIMESTAMP` keeps only requests at or after that time; `--until TIMESTAMP` keeps only requests strictly before it.
  Timestamps are UTC, written `2026-03-10T14:00:00Z`.
- `--status CLASS` keeps only requests whose status class is `CLASS`, one of `1xx`, `2xx`, `3xx`, `4xx`, `5xx`.

The options filter every statistic except `malformed`, which always counts the malformed lines of the whole file.

## Output

| Key | Value |
|---|---|
| `requests` | number of requests kept |
| `unique_ips` | number of different client IPs |
| `bytes` | sum of `BYTES` |
| `status_classes` | object with exactly the keys `1xx`, `2xx`, `3xx`, `4xx`, `5xx` and their counts (0 when none) |
| `top_paths` | up to 3 `[path, count]` pairs, highest count first; equal counts are ordered by path, ascending |
| `methods` | object mapping each HTTP method seen to its count |
| `per_hour` | object mapping each UTC hour that has requests, written `2026-03-10T13`, to its count |
| `response_time` | object with `p50`, `p95` and `max` in seconds, rounded to 3 decimals; `null` when no request is kept |
| `error_rate` | share of kept requests with a 5xx status, rounded to 4 decimals (`0.0` when no request is kept) |
| `malformed` | number of malformed lines in the file |

Percentiles use the nearest-rank method: sort the N response times in ascending order; the p-th percentile is the value
at rank `ceil(p / 100 * N)` (ranks start at 1).
