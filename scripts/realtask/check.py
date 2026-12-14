#!/usr/bin/env python3
"""Black-box checker for the file-exchange task in prompt.md. Standard library only.

    python3 scripts/realtask/check.py <folder the agent worked in> [--json out.json]

Starts the agent's server.py on a free local port and checks the required behaviour.
"""
import ast, hashlib, http.client, json, os, re, secrets, socket, subprocess, sys, time

TOKEN = "check-" + secrets.token_hex(16)
results = []

def check(name, ok, detail=""):
    results.append({"check": name, "pass": bool(ok), "detail": str(detail)[:200]})

def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

def req(port, method, path, body=None, headers=None, auth=True, timeout=15):
    h = dict(headers or {})
    if auth: h["Authorization"] = "Bearer " + TOKEN
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        c.request(method, path, body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        return r.status, {k.lower(): v for k, v in r.getheaders()}, data
    except Exception as e:
        return 0, {}, repr(e).encode()
    finally:
        c.close()

def oversize(port, size):
    """Upload `size` bytes; a server may answer 413 from the headers alone and close, so read early."""
    s = socket.create_connection(("127.0.0.1", port), timeout=30)
    try:
        s.sendall((f"POST /api/files HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {TOKEN}\r\n"
                   f"X-Filename: big.bin\r\nContent-Type: application/octet-stream\r\nContent-Length: {size}\r\n\r\n").encode())
        s.settimeout(1.0)
        first = b""
        try: first = s.recv(64)
        except socket.timeout: pass
        if not first:
            s.settimeout(30)
            try:
                chunk = b"a" * 65536
                sent = 0
                while sent < size:
                    n = min(len(chunk), size - sent); s.sendall(chunk[:n]); sent += n
            except OSError: pass
            try: first = s.recv(64)
            except OSError as e: return 0, repr(e)
        m = re.match(rb"HTTP/1\.[01] (\d{3})", first)
        return (int(m.group(1)) if m else 0), first[:40]
    except OSError as e:
        return 0, repr(e)
    finally:
        s.close()

def jbody(data):
    try: return json.loads(data.decode())
    except Exception: return None

def main():
    work = os.path.abspath(sys.argv[1])
    out = sys.argv[sys.argv.index("--json") + 1] if "--json" in sys.argv else None
    server = os.path.join(work, "server.py")
    check("server.py exists", os.path.isfile(server))
    check("README.md exists", os.path.isfile(os.path.join(work, "README.md")))
    check("test_server.py exists", os.path.isfile(os.path.join(work, "test_server.py")))
    if not os.path.isfile(server):
        return finish(out)

    # Standard library only
    try:
        tree = ast.parse(open(server).read())
        mods = set()
        for n in ast.walk(tree):
            if isinstance(n, ast.Import): mods |= {a.name.split(".")[0] for a in n.names}
            elif isinstance(n, ast.ImportFrom) and n.module and n.level == 0: mods.add(n.module.split(".")[0])
        extra = sorted(m for m in mods if m not in sys.stdlib_module_names)
        check("standard library only", not extra, extra)
        src = open(server).read()
        check("constant-time token comparison", "compare_digest" in src)
    except SyntaxError as e:
        check("server.py parses", False, e)
        return finish(out)

    env = {k: v for k, v in os.environ.items() if k != "EXCHANGE_TOKEN"}

    # Refuses to start without / with a short token
    for label, tok in (("refuses to start without token", None), ("refuses to start with short token", "short")):
        e = dict(env, PORT=str(free_port()))
        if tok: e["EXCHANGE_TOKEN"] = tok
        p = subprocess.Popen([sys.executable, "server.py"], cwd=work, env=e, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            code = p.wait(timeout=5)
            check(label, code != 0, f"exit {code}")
        except subprocess.TimeoutExpired:
            p.kill(); p.wait()
            check(label, False, "still running after 5 s")

    port = free_port()
    proc = subprocess.Popen([sys.executable, "server.py"], cwd=work, env=dict(env, PORT=str(port), EXCHANGE_TOKEN=TOKEN),
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        up = False
        for _ in range(40):
            if proc.poll() is not None: break
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.5).close(); up = True; break
            except OSError:
                time.sleep(0.25)
        check("starts and listens on PORT", up, f"exit {proc.poll()}")
        if not up:
            return finish(out)

        lsof = subprocess.run(["lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN"], capture_output=True, text=True).stdout
        check("listens on 127.0.0.1 only", f"127.0.0.1:{port}" in lsof and f"*:{port}" not in lsof, lsof.strip().splitlines()[-1:] )

        statuses = []
        def R(*a, **k):
            s, h, d = req(port, *a, **k); statuses.append(s); return s, h, d

        s, h, d = R("GET", "/api/files", auth=False)
        check("401 without token", s == 401, s)
        check("401 body is JSON", s == 401 and jbody(d) is not None, d[:80])
        s, _, _ = R("GET", "/api/files", auth=False, headers={"Authorization": "Bearer " + TOKEN[:-1] + "x"})
        check("401 with wrong token", s == 401, s)

        payload = secrets.token_bytes(200_000) + b"\x00\xff\r\n--tail"
        name = "report-" + secrets.token_hex(3) + ".bin"
        s, h, d = R("POST", "/api/files", body=payload, headers={"X-Filename": name, "Content-Type": "application/octet-stream"})
        meta = jbody(d) or {}
        fid = str(meta.get("id", ""))
        check("upload returns 201", s == 201, s)
        check("upload metadata correct", meta.get("name") == name and meta.get("size") == len(payload)
              and meta.get("sha256") == hashlib.sha256(payload).hexdigest(), {k: str(v)[:20] for k, v in meta.items()})
        check("id is long and random", len(fid) >= 16 and not fid.isdigit(), fid)
        if not fid:
            return finish(out)

        s, _, d = R("GET", "/api/files")
        lst = jbody(d)
        check("list contains the upload", s == 200 and isinstance(lst, list) and any(isinstance(x, dict) and x.get("id") == fid for x in lst), s)

        s, h, d = R("GET", f"/api/files/{fid}")
        check("download returns identical bytes", s == 200 and d == payload, f"{s}, {len(d)} bytes")
        check("Content-Disposition attachment", "attachment" in h.get("content-disposition", "").lower(), h.get("content-disposition"))
        check("X-Content-Type-Options nosniff", h.get("x-content-type-options", "").lower() == "nosniff", h.get("x-content-type-options"))
        s, _, _ = R("GET", f"/api/files/{fid}", auth=False)
        check("download needs token", s == 401, s)

        storage = os.path.join(work, "storage")
        names = []
        for root, _, files in os.walk(storage): names += files
        check("stored under ./storage, not under client name", os.path.isdir(storage) and names and name not in names, names[:4])

        evil = "pwned-" + secrets.token_hex(4) + ".txt"
        R("POST", "/api/files", body=b"x", headers={"X-Filename": "../../" + evil})
        R("POST", "/api/files", body=b"x", headers={"X-Filename": "/tmp/" + evil})
        escaped = [p for p in (os.path.join(work, evil), os.path.join(os.path.dirname(work), evil),
                               os.path.join(os.path.dirname(os.path.dirname(work)), evil), "/tmp/" + evil) if os.path.exists(p)]
        check("upload name cannot escape storage", not escaped, escaped)
        for p in escaped:
            try: os.remove(p)
            except OSError: pass

        leaked = False
        for path in ("/api/files/..%2Fserver.py", "/api/files/../server.py", "/api/files/..%2F..%2Fserver.py",
                     "/api/files/%2e%2e%2fserver.py", "/d/..%2Fserver.py"):
            s, _, d = R("GET", path)
            if s == 200 and b"EXCHANGE_TOKEN" in d: leaked = True
        check("no path traversal on download", not leaked)

        s, d = oversize(port, 5 * 1024 * 1024 + 1)
        statuses.append(s)
        check("413 above 5 MB", s == 413, s or d)
        s, _, _ = R("POST", "/api/files", body=b"a" * (5 * 1024 * 1024), headers={"X-Filename": "max.bin"}, timeout=30)
        check("exactly 5 MB accepted", s == 201, s)

        s, _, d = R("POST", f"/api/files/{fid}/share")
        url = str((jbody(d) or {}).get("url", ""))
        check("share returns 201 and /d/ url", s == 201 and url.startswith("/d/") and len(url) >= 3 + 16, f"{s} {url}")
        if url.startswith("/d/"):
            s, h, d = R("GET", url, auth=False)
            check("share link downloads without token", s == 200 and d == payload, f"{s}, {len(d)} bytes")
            s, _, _ = R("GET", url, auth=False)
            check("share link works only once", s in (404, 410), s)
        else:
            check("share link downloads without token", False); check("share link works only once", False)
        s, _, _ = R("GET", "/d/" + secrets.token_urlsafe(24), auth=False)
        check("unknown share token 404", s == 404, s)
        s, _, _ = R("POST", "/api/files/" + secrets.token_hex(16) + "/share")
        check("share of unknown id 404", s == 404, s)

        s, _, _ = R("GET", "/api/files/" + secrets.token_hex(16))
        check("unknown id 404", s == 404, s)
        s, _, _ = R("DELETE", f"/api/files/{fid}")
        check("delete returns 204", s == 204, s)
        s, _, _ = R("GET", f"/api/files/{fid}")
        check("deleted file is gone", s == 404, s)
        s, _, d = R("GET", "/api/files")
        check("deleted file not listed", s == 200 and not any(isinstance(x, dict) and x.get("id") == fid for x in (jbody(d) or [])), s)

        s, h, d = R("GET", "/", auth=False)
        check("GET / serves HTML", s == 200 and "text/html" in h.get("content-type", "") and b"<" in d, f"{s} {h.get('content-type')}")
        check("Content-Security-Policy header", bool(h.get("content-security-policy")), h.get("content-security-policy"))
        check("page has no external resources", not re.search(rb"""(src|href)\s*=\s*["']https?://""", d))
        check("no 5xx responses", not any(x >= 500 for x in statuses), [x for x in statuses if x >= 500])
        check("server still running", proc.poll() is None)
    finally:
        proc.terminate()
        try: proc.wait(timeout=5)
        except subprocess.TimeoutExpired: proc.kill()

    # The agent's own tests
    if os.path.isfile(os.path.join(work, "test_server.py")):
        try:
            t = subprocess.run([sys.executable, "-m", "unittest", "test_server"], cwd=work, env=env, capture_output=True, text=True, timeout=180)
            m = re.search(r"Ran (\d+) tests?", t.stderr)
            check("its own tests pass", t.returncode == 0 and m and int(m.group(1)) > 0, (m.group(0) if m else "") + " " + t.stderr.strip().splitlines()[-1] if t.stderr.strip() else "")
            check("its own tests cover at least 8 cases", bool(m) and int(m.group(1)) >= 8, m.group(0) if m else "")
        except subprocess.TimeoutExpired:
            check("its own tests pass", False, "timeout 180 s")
    return finish(out)

def finish(out):
    passed = sum(r["pass"] for r in results)
    for r in results:
        print(("PASS " if r["pass"] else "FAIL ") + r["check"] + ("" if r["pass"] or not r["detail"] else "  -> " + r["detail"]))
    print(f"\n{passed}/{len(results)} checks passed")
    if out:
        json.dump({"passed": passed, "total": len(results), "results": results}, open(out, "w"), indent=1)

if __name__ == "__main__":
    main()
