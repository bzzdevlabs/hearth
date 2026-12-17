"""Deterministic access-log generator used for the seed sample and for the hidden logs."""
import datetime as dt, random

PATHS = ["/", "/login", "/api/items", "/api/items/42", "/static/app.js", "/static/app.css", "/search", "/cart", "/checkout", "/health"]
UAS = ["Mozilla/5.0 (Macintosh)", "curl/8.4.0", "Mozilla/5.0 (X11; Linux x86_64)", "python-requests/2.32"]
BAD = ['203.0.113.9 - - [10/Mar/2026:13:55:36 +0000] "GET /broken HTTP/1.1" 200', 'garbage line without structure',
       '198.51.100.7 - - [31/Feb/2026:10:00:00 +0000] "GET /baddate HTTP/1.1" 200 512 "-" "curl/8.4.0" 0.010',
       '198.51.100.7 - - [10/Mar/2026:10:00:00 +0000] "GET /badstatus HTTP/1.1" abc 512 "-" "curl/8.4.0" 0.010',
       '198.51.100.7 - - [10/Mar/2026:10:00:00 +0000] "GET /nort HTTP/1.1" 200 512 "-" "curl/8.4.0"',
       '198.51.100.7 - - [10/Mar/2026:10:00:00 +0000] "GET /status999 HTTP/1.1" 999 512 "-" "curl/8.4.0" 0.010']


def make(seed, n, malformed=0, zones=("+0000",), blanks=0, day=10):
    rng = random.Random(seed)
    ips = [f"192.0.2.{rng.randint(1, 60)}" for _ in range(max(4, n // 12))] + ["2001:db8::1", "2001:db8::2f"]
    weights = [rng.randint(1, 9) for _ in PATHS]
    t = dt.datetime(2026, 3, day, 9, rng.randint(0, 59), 0, tzinfo=dt.timezone.utc)
    lines = []
    for _ in range(n):
        t += dt.timedelta(seconds=rng.randint(1, 140))
        zone = rng.choice(zones); off = dt.timedelta(hours=int(zone[:3]), minutes=int(zone[0] + zone[3:]))
        stamp = (t + off).strftime("%d/%b/%Y:%H:%M:%S ") + zone
        path = rng.choices(PATHS, weights)[0]
        if rng.random() < 0.25: path += rng.choice(["?q=shoes", "?page=2&sort=asc", "?utm=x"])
        status = rng.choices([200, 201, 204, 301, 304, 400, 401, 404, 500, 502, 503, 101], [50, 4, 3, 4, 6, 3, 3, 8, 3, 2, 1, 1])[0]
        size = "-" if status in (204, 304) or rng.random() < 0.03 else str(rng.randint(120, 90000))
        method = rng.choices(["GET", "POST", "PUT", "DELETE", "HEAD"], [70, 18, 4, 3, 5])[0]
        rt = rng.choice([rng.uniform(0.001, 0.3), rng.uniform(0.001, 0.3), rng.uniform(0.3, 4.0)])
        ref = rng.choice(["-", "https://example.org/", "https://example.org/search?q=a b"])
        lines.append(f'{rng.choice(ips)} - {rng.choice(["-", "alice", "bob"])} [{stamp}] "{method} {path} HTTP/1.1" {status} {size} "{ref}" "{rng.choice(UAS)}" {rt:.3f}')
    for i in range(malformed): lines.insert(rng.randint(0, len(lines)), BAD[i % len(BAD)])
    for _ in range(blanks): lines.insert(rng.randint(0, len(lines)), "")
    return "\n".join(lines) + "\n"
