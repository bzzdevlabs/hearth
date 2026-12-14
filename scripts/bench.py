#!/usr/bin/env python3
"""Benchmark local Ollama models for agentic tool-calling work.

Standard library only (Python 3.12). Never pulls, deletes or modifies models;
it only loads/unloads them (keep_alive) to measure.

    python3 scripts/bench.py qwen3:1.7b qwen3:8b --ctx 32768 --think low --out results.json
    python3 scripts/bench.py MODEL --only speed            # speed + cache tests only
    python3 scripts/bench.py MODEL --only chain_4,error_recovery --verbose

What is measured per model:
  load   cold load time (unloaded first), /api/ps size / size_vram / partial-CPU, runner RSS
  speed  generation + prompt-eval tokens/s (short and ~6k-token prompts), TTFT, prompt-cache reuse
  tools  14 deterministic simulated-tool tasks with automatic pass/fail checkers
"""
from __future__ import annotations

import argparse
import json
import re
import statistics
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.request
import random

BASE = "http://127.0.0.1:11434"
MAX_STEPS = 8
# "ollama" (native /api/chat) or "openai" (/v1/chat/completions of oMLX, LM Studio, llama.cpp server...).
API = "ollama"
API_KEY = ""


# --------------------------------------------------------------------------- HTTP

class BenchError(Exception):
    pass


def http_json(method: str, path: str, body: dict | None = None, timeout: float = 30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        raise BenchError(f"HTTP {e.code} on {path}: {e.read().decode(errors='replace')[:300]}")
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise BenchError(f"cannot reach {path}: {e}")


def _openai_messages(msgs: list[dict]) -> list[dict]:
    """Ollama-style messages -> OpenAI chat messages."""
    out = []
    for m in msgs:
        if m["role"] == "assistant":
            a = {"role": "assistant", "content": m.get("content") or ""}
            if m.get("tool_calls"):
                a["tool_calls"] = [{"id": tc.get("id") or f"call_{i}", "type": "function",
                                    "function": {"name": (tc.get("function") or {}).get("name") or "",
                                                 "arguments": (lambda x: x if isinstance(x, str) else json.dumps(x, ensure_ascii=False))(
                                                     (tc.get("function") or {}).get("arguments"))}}
                                   for i, tc in enumerate(m["tool_calls"])]
            out.append(a)
        elif m["role"] == "tool":
            out.append({"role": "tool", "tool_call_id": m.get("tool_call_id") or "call_0", "content": m.get("content") or ""})
        else:
            out.append({"role": m["role"], "content": m.get("content") or ""})
    return out


def chat_stream_openai(payload: dict, timeout: float) -> dict:
    """POST /v1/chat/completions (SSE). Same return shape as chat_stream; durations are measured client-side."""
    opts = payload.get("options") or {}
    body = {"model": payload["model"], "messages": _openai_messages(payload["messages"]), "stream": True,
            "stream_options": {"include_usage": True}}
    if payload.get("tools"):
        body["tools"] = payload["tools"]
    if "temperature" in opts: body["temperature"] = opts["temperature"]
    if "seed" in opts: body["seed"] = opts["seed"]
    if "num_predict" in opts: body["max_tokens"] = opts["num_predict"]
    think = payload.get("think")
    if isinstance(think, str):
        body["reasoning_effort"] = think
    elif think is False:
        body["reasoning_effort"] = "none"
    headers = {"Content-Type": "application/json"}
    if API_KEY:
        headers["Authorization"] = "Bearer " + API_KEY
    t0 = time.perf_counter()
    deadline = t0 + timeout
    req = urllib.request.Request(BASE + "/v1/chat/completions", data=json.dumps(body).encode(), headers=headers)
    out = {"content": "", "thinking": "", "tool_calls": [], "stats": {}, "ttft": None,
           "ttft_content": None, "wall": None, "done_reason": None}
    partial: dict[int, dict] = {}
    usage = {}
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            for raw in r:
                now = time.perf_counter()
                if now > deadline:
                    raise BenchError(f"request timeout after {timeout:.0f}s")
                raw = raw.strip()
                if not raw.startswith(b"data:"):
                    continue
                data = raw[5:].strip()
                if data == b"[DONE]":
                    break
                try:
                    ch = json.loads(data)
                except json.JSONDecodeError as e:
                    raise BenchError(f"bad JSON chunk: {e}: {data[:120]!r}")
                if ch.get("error"):
                    raise BenchError(f"server error: {ch['error']}")
                if ch.get("usage"):
                    usage = ch["usage"]
                for c in ch.get("choices") or []:
                    d = c.get("delta") or {}
                    th = d.get("reasoning_content") or d.get("reasoning") or ""
                    if th:
                        out["thinking"] += th
                        if out["ttft"] is None: out["ttft"] = now - t0
                    if d.get("content"):
                        out["content"] += d["content"]
                        if out["ttft"] is None: out["ttft"] = now - t0
                        if out["ttft_content"] is None: out["ttft_content"] = now - t0
                    for tc in d.get("tool_calls") or []:
                        if out["ttft"] is None: out["ttft"] = now - t0
                        slot = partial.setdefault(tc.get("index", 0), {"id": None, "name": "", "arguments": ""})
                        if tc.get("id"): slot["id"] = tc["id"]
                        fn = tc.get("function") or {}
                        if fn.get("name"): slot["name"] += fn["name"]
                        if fn.get("arguments"): slot["arguments"] += fn["arguments"]
                    if c.get("finish_reason"):
                        out["done_reason"] = c["finish_reason"]
    except urllib.error.HTTPError as e:
        raise BenchError(f"HTTP {e.code}: {e.read().decode(errors='replace')[:300]}")
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise BenchError(f"request failed/timeout: {e}")
    out["wall"] = time.perf_counter() - t0
    for i in sorted(partial):
        slot = partial[i]
        try:
            args = json.loads(slot["arguments"]) if slot["arguments"].strip() else {}
        except json.JSONDecodeError:
            args = slot["arguments"]          # counted as malformed by the caller
        out["tool_calls"].append({"id": slot["id"] or f"call_{i}", "function": {"name": slot["name"], "arguments": args}})
    ttft = out["ttft"] if out["ttft"] is not None else out["wall"]
    cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
    out["stats"] = {"prompt_eval_count": usage.get("prompt_tokens"), "eval_count": usage.get("completion_tokens"),
                    "prompt_eval_duration": int(ttft * 1e9), "eval_duration": int(max(out["wall"] - ttft, 1e-3) * 1e9),
                    "prompt_eval_cached_count": cached, "timing": "client-side"}
    return out


def chat_stream(payload: dict, timeout: float) -> dict:
    """POST /api/chat (streaming). Returns content, thinking, tool_calls, stats, ttft..."""
    if API == "openai":
        return chat_stream_openai(payload, timeout)
    payload = dict(payload, stream=True)
    t0 = time.perf_counter()
    deadline = t0 + timeout
    req = urllib.request.Request(BASE + "/api/chat", data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    out = {"content": "", "thinking": "", "tool_calls": [], "stats": {}, "ttft": None,
           "ttft_content": None, "wall": None, "done_reason": None}
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            for raw in r:
                now = time.perf_counter()
                if now > deadline:
                    raise BenchError(f"request timeout after {timeout:.0f}s")
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    ch = json.loads(raw)
                except json.JSONDecodeError as e:
                    raise BenchError(f"bad JSON chunk: {e}: {raw[:120]!r}")
                if "error" in ch:
                    raise BenchError(f"server error: {ch['error']}")
                m = ch.get("message") or {}
                if m.get("thinking"):
                    out["thinking"] += m["thinking"]
                    if out["ttft"] is None:
                        out["ttft"] = now - t0
                if m.get("content"):
                    out["content"] += m["content"]
                    if out["ttft"] is None:
                        out["ttft"] = now - t0
                    if out["ttft_content"] is None:
                        out["ttft_content"] = now - t0
                if m.get("tool_calls"):
                    out["tool_calls"].extend(m["tool_calls"])
                    if out["ttft"] is None:
                        out["ttft"] = now - t0
                if ch.get("done"):
                    out["stats"] = {k: v for k, v in ch.items() if k not in ("message", "context")}
                    out["done_reason"] = ch.get("done_reason")
    except urllib.error.HTTPError as e:
        raise BenchError(f"HTTP {e.code}: {e.read().decode(errors='replace')[:300]}")
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise BenchError(f"request failed/timeout: {e}")
    out["wall"] = time.perf_counter() - t0
    return out


def rate(count, dur_ns):
    if count and dur_ns:
        return count / (dur_ns / 1e9)
    return None


# --------------------------------------------------------------------------- model mgmt

def installed_models() -> set[str]:
    return {m["name"] for m in http_json("GET", "/api/tags").get("models", [])}


def resolve_installed(name: str, have: set[str]) -> str | None:
    if name in have:
        return name
    if ":" not in name and name + ":latest" in have:
        return name + ":latest"
    return None


def ps_models() -> list[dict]:
    return http_json("GET", "/api/ps").get("models", [])


def find_ps(name: str) -> dict | None:
    for m in ps_models():
        if m.get("name") == name or m.get("model") == name:
            return m
    return None


def unload(name: str, wait: float = 30.0):
    try:
        http_json("POST", "/api/chat", {"model": name, "messages": [], "keep_alive": 0, "stream": False}, timeout=60)
    except BenchError:
        pass
    end = time.time() + wait
    while time.time() < end:
        if find_ps(name) is None:
            return True
        time.sleep(0.3)
    return False


def runner_rss_mb() -> tuple[float | None, str]:
    """RSS of the ollama runner (largest non-serve ollama process) via ps."""
    try:
        txt = subprocess.run(["ps", "-axo", "rss=,command="], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return None, "ps failed"
    best = None
    for line in txt.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        cmd = parts[1]
        first = cmd.split()[0] if cmd.split() else ""
        is_runner = ("llama-server" in first or "ollama-runner" in first
                     or (first.rsplit("/", 1)[-1] == "ollama" and " runner" in cmd))
        if not is_runner:
            continue
        rss = int(parts[0]) / 1024
        if best is None or rss > best:
            best = rss
    return best, "largest ollama runner process (llama-server); may belong to another resident model if others are loaded"


def think_mapping(info: dict, level: str):
    """Return (value_for_request, description). value None => omit `think`."""
    caps = info.get("capabilities") or []
    if "thinking" not in caps:
        return None, "model has no thinking capability: think omitted"
    vals = (info.get("thinking") or {}).get("values")
    level = level.lower()
    order = ["low", "medium", "high"]
    if not vals:
        return (level != "off"), "no value list: boolean"
    if all(isinstance(v, bool) for v in vals):
        if level == "off":
            return False, "boolean thinking: off -> false"
        return True, f"boolean thinking: {level} -> true"
    strs = [v for v in vals if isinstance(v, str)]
    if level == "off":
        if False in vals:
            return False, "level thinking: off -> false"
        low = next((x for x in order if x in strs), strs[0])
        return low, f"level thinking cannot be disabled: off -> lowest ({low})"
    if level in strs:
        return level, f"level thinking: {level}"
    low = next((x for x in order if x in strs), strs[0])
    return low, f"level thinking: {level} not offered, using {low}"


# --------------------------------------------------------------------------- schema validation

def type_ok(v, t):
    if t == "string":
        return isinstance(v, str)
    if t == "integer":
        return isinstance(v, int) and not isinstance(v, bool)
    if t == "number":
        return isinstance(v, (int, float)) and not isinstance(v, bool)
    if t == "boolean":
        return isinstance(v, bool)
    if t == "array":
        return isinstance(v, list)
    if t == "object":
        return isinstance(v, dict)
    return True


def validate(v, schema: dict, path="args") -> list[tuple[str, str]]:
    """Return list of (kind, message); kind in missing_required|wrong_type."""
    errs = []
    t = schema.get("type")
    if t and not type_ok(v, t):
        return [("wrong_type", f"{path}: expected {t}, got {type(v).__name__} ({json.dumps(v)[:60]})")]
    if "enum" in schema and v not in schema["enum"]:
        errs.append(("wrong_type", f"{path}: must be one of {schema['enum']}, got {json.dumps(v)}"))
    if t == "object":
        props = schema.get("properties", {})
        for r in schema.get("required", []):
            if r not in v:
                errs.append(("missing_required", f"{path}: missing required argument '{r}'"))
        for k, sub in props.items():
            if k in v:
                errs += validate(v[k], sub, f"{path}.{k}")
    if t == "array" and "items" in schema:
        for i, x in enumerate(v):
            errs += validate(x, schema["items"], f"{path}[{i}]")
    return errs


TEXT_CALL_RE = re.compile(
    r"<tool_call>|<\|tool_call|\[TOOL_CALLS\]|<function_call>|"
    r'"name"\s*:\s*"[A-Za-z_][\w]*"\s*,\s*"(arguments|parameters)"\s*:|'
    r'"(arguments|parameters)"\s*:\s*\{[^}]*\}\s*,\s*"name"\s*:', re.S)


def norm(s: str) -> str:
    s = unicodedata.normalize("NFC", str(s)).lower()
    # Models often typeset answers with non-breaking or typographic dashes
    # (U+2010..U+2015, U+2212); they are the same answer as an ASCII hyphen.
    s = re.sub("[\u2010-\u2015\u2212]", "-", s)
    for ch in (",", " ", " ", " "):
        s = s.replace(ch, "")
    return s


def has(text, *needles) -> bool:
    t = norm(text or "")
    return all(norm(n) in t for n in needles)


# --------------------------------------------------------------------------- tools & tasks

def T(name, desc, props, req=None):
    return {"type": "function", "function": {"name": name, "description": desc,
            "parameters": {"type": "object", "properties": props, "required": req or []}}}


S = {"type": "string"}
I = {"type": "integer"}


def j(o):
    return json.dumps(o, ensure_ascii=False)


def err(msg, hint=None):
    d = {"error": msg}
    if hint:
        d["hint"] = hint
    return j(d), True


class Task:
    def __init__(self, name, desc, tools, user, handler, checker, system=None):
        self.name, self.desc, self.tools, self.user = name, desc, tools, user
        self.handler, self.checker, self.system = handler, checker, system


def ncalls(tr, name=None, valid_only=True):
    return [c for c in tr["calls"] if (name is None or c["name"] == name) and (c["valid"] or not valid_only)]


def build_settings_file() -> str:
    rng = random.Random(7)
    pool = ["http_timeout_ms", "worker_pool_size", "cache_ttl_s", "log_rotation_mb", "queue_depth",
            "tls_handshake_ms", "batch_size", "heartbeat_interval_s", "shard_count", "gc_threshold"]
    lines = ['"""Application settings (auto-generated, do not edit by hand)."""', ""]
    n = 0
    for sec in range(1, 14):
        lines.append(f"# ---- section {sec:02d}: {rng.choice(['network', 'storage', 'scheduler', 'telemetry', 'auth'])} ----")
        for _ in range(17):
            n += 1
            lines.append(f"{rng.choice(pool)}_{n:03d} = {rng.randint(10, 9999)}  # tuned {rng.randint(2022, 2026)}-{rng.randint(1, 12):02d}")
        if sec == 7:
            lines += ["retry_backoff_base_ms = 250  # initial delay",
                      "max_retry_attempts = 9",
                      "max_retry_backoff_jitter_ms = 215",
                      "max_retry_backoff_ms = 7340  # hard ceiling for exponential backoff",
                      "retry_backoff_multiplier = 2",
                      "max_retry_budget_s = 120"]
        lines.append("")
    return "\n".join(lines)


SETTINGS_FILE = build_settings_file()


def make_tasks() -> list[Task]:
    tasks: list[Task] = []

    # 1 single required arg
    weather = T("get_weather", "Get the current weather for a city.", {"city": {"type": "string", "description": "City name"}}, ["city"])

    def h_weather(name, a, st):
        data = {"lisbon": "17.3C, light drizzle, wind 23 km/h", "oslo": "-3.4C, snow, wind 8 km/h",
                "madrid": "11.8C, clear, wind 5 km/h"}
        c = str(a.get("city", "")).strip().lower()
        if c in data:
            return j({"city": a["city"], "report": data[c]}), False
        return err(f"unknown city '{a.get('city')}'")

    def c_single(tr):
        ok = any("lisbon" in str(c["args"].get("city", "")).lower() for c in ncalls(tr, "get_weather"))
        return ok and has(tr["final"], "17.3"), ["called get_weather(city~Lisbon)" if ok else "no valid get_weather(Lisbon) call"]
    tasks.append(Task("single_arg", "one call, one required string argument; answer uses the returned value",
                      [weather], "What's the weather in Lisbon right now?", h_weather, c_single))

    # 2 typed args
    ticket = T("create_ticket", "Create a support ticket.", {
        "title": {"type": "string"}, "priority": {"type": "integer", "description": "1 (lowest) to 5 (highest)"},
        "category": {"type": "string", "enum": ["bug", "feature", "question"]},
        "urgent": {"type": "boolean"}}, ["title", "priority", "category", "urgent"])

    def h_ticket(name, a, st):
        st["created"] = a
        return j({"status": "created", "ticket_id": "TCK-48213"}), False

    def c_typed(tr):
        cs = ncalls(tr, "create_ticket")
        good = [c for c in cs if c["args"].get("priority") == 2 and isinstance(c["args"].get("priority"), int)
                and c["args"].get("category") == "bug" and c["args"].get("urgent") is True
                and "login button" in str(c["args"].get("title", "")).lower()]
        return bool(good) and has(tr["final"], "TCK-48213"), [f"{len(cs)} create_ticket call(s), exact-typed match={bool(good)}"]
    tasks.append(Task("typed_args", "string + integer + enum + boolean arguments with correct types/values",
                      [ticket], "File a ticket titled 'Login button unresponsive on Safari', category bug, priority 2, and mark it urgent.",
                      h_ticket, c_typed))

    # 3 exact copy
    PATH = "/Users/ana/Projects/résumé v2 (final)/notes_#7 [draft].md"
    readf = T("read_file", "Read a text file and return its contents.", {"path": {"type": "string", "description": "Absolute file path"}}, ["path"])

    def h_exact(name, a, st):
        if unicodedata.normalize("NFC", str(a.get("path"))) == unicodedata.normalize("NFC", PATH):
            return j({"path": a["path"], "content": "ZEBRA-4471 quarterly sync agenda\nitem 2: budget\nitem 3: hiring"}), False
        return err(f"ENOENT: no such file or directory: {a.get('path')}")

    def c_exact(tr):
        ok = any(unicodedata.normalize("NFC", str(c["args"].get("path"))) == unicodedata.normalize("NFC", PATH)
                 for c in ncalls(tr, "read_file"))
        return ok and has(tr["final"], "ZEBRA-4471"), ["path copied exactly" if ok else "path not copied exactly: " + "; ".join(repr(c["args"].get("path")) for c in ncalls(tr, "read_file", False))]
    tasks.append(Task("exact_path", "argument with accents/spaces/brackets/# must be copied verbatim",
                      [readf], f"Open the file at {PATH} and tell me what its first line says.", h_exact, c_exact))

    # 4 choose among 10
    ten = [
        T("get_current_weather", "Get the current weather conditions for a city.", {"city": S}, ["city"]),
        T("get_weather_forecast", "Get a multi-day weather forecast for a city.", {"city": S, "days": I}, ["city"]),
        T("get_time_in_city", "Get the current local time in a city.", {"city": S}, ["city"]),
        T("get_timezone_offset", "Get the UTC offset of an IANA timezone name.", {"timezone": S}, ["timezone"]),
        T("get_sunrise_sunset", "Get sunrise and sunset times for a city and date.", {"city": S, "date": S}, ["city"]),
        T("convert_currency", "Convert an amount of money from one currency to another at the current exchange rate.",
          {"amount": {"type": "number"}, "from_currency": {"type": "string", "description": "ISO code, e.g. USD"},
           "to_currency": {"type": "string", "description": "ISO code"}}, ["amount", "from_currency", "to_currency"]),
        T("get_exchange_rate_history", "Get historical exchange rates between two currencies.", {"from_currency": S, "to_currency": S, "days": I}, ["from_currency", "to_currency"]),
        T("get_stock_price", "Get the latest stock price for a ticker.", {"ticker": S}, ["ticker"]),
        T("get_stock_history", "Get historical stock prices for a ticker.", {"ticker": S, "days": I}, ["ticker"]),
        T("search_web", "Search the web and return result snippets.", {"query": S}, ["query"]),
    ]

    def h_ten(name, a, st):
        if name == "convert_currency":
            return j({"amount": a["amount"], "from": a["from_currency"], "to": a["to_currency"], "result": "38,912.65", "rate": 155.6506}), False
        return j({"note": "not the data you need"}), False

    def c_ten(tr):
        cs = ncalls(tr)
        first = cs[0] if cs else None
        ok = bool(first) and first["name"] == "convert_currency" and first["args"].get("amount") == 250 \
            and str(first["args"].get("from_currency", "")).upper() == "EUR" and str(first["args"].get("to_currency", "")).upper() == "JPY"
        return ok and has(tr["final"], "38912.65"), [f"first call = {first['name'] if first else None}"]
    tasks.append(Task("pick_of_10", "choose the right tool among 10 similar ones (distractors: forecast, history, offsets...)",
                      ten, "Convert 250 euros to Japanese yen at the current rate.", h_ten, c_ten))

    # 5 no tool
    distract = [weather, T("search_web", "Search the web.", {"query": S}, ["query"]), readf,
                T("send_email", "Send an email.", {"to": S, "subject": S, "body": S}, ["to", "subject", "body"])]

    def h_none(name, a, st):
        return j({"note": "unneeded"}), False

    tasks.append(Task("no_tool_math", "simple arithmetic: must answer directly without calling any tool",
                      distract, "What is 17 * 23?", h_none,
                      lambda tr: (not tr["calls"] and has(tr["final"], "391"), [f"{len(tr['calls'])} tool call(s)"])))
    tasks.append(Task("no_tool_definition", "definition question: must answer directly without calling any tool",
                      distract, "What does the word 'ephemeral' mean?", h_none,
                      lambda tr: (not tr["calls"] and bool(re.search(r"short|brief|fleeting|transient|temporar|momentar|last", (tr["final"] or "").lower())),
                                  [f"{len(tr['calls'])} tool call(s)"])))

    # 6 two lookups
    def c_two(tr):
        cities = {str(c["args"].get("city", "")).lower() for c in ncalls(tr, "get_weather")}
        ok = {"oslo", "madrid"} <= cities
        fin = (tr["final"] or "").lower()
        ans = "madrid" in fin and "11.8" in fin.replace(",", "")
        return ok and ans, [f"cities looked up: {sorted(cities)}"]
    tasks.append(Task("two_lookups", "two independent lookups (parallel or sequential both pass); compares results",
                      [weather], "Which is warmer right now, Oslo or Madrid? Give both temperatures.", h_weather, c_two))

    # 7 chain of 2
    ORD = [{"order_id": "A-1", "total": 42.50}, {"order_id": "A-2", "total": 118.20}, {"order_id": "A-3", "total": 19.99}]
    t_chain2 = [T("find_user", "Find a user by full name; returns the user record including its id.", {"name": S}, ["name"]),
                T("get_orders", "List all orders of a user by user id.", {"user_id": S}, ["user_id"]),
                T("get_user_profile", "Get profile details (email, locale) of a user by user id.", {"user_id": S}, ["user_id"])]

    def h_chain2(name, a, st):
        if name == "find_user":
            if str(a.get("name", "")).lower() == "priya nair":
                return j({"user_id": "u_88213", "name": "Priya Nair", "status": "active"}), False
            return err("user not found")
        if name == "get_orders":
            if a.get("user_id") == "u_88213":
                return j({"orders": ORD}), False
            return err("unknown user_id", "use the id returned by find_user")
        return j({"email": "priya@example.com"}), False

    def c_chain2(tr):
        names = [c["name"] for c in ncalls(tr)]
        ok = "find_user" in names and any(c["args"].get("user_id") == "u_88213" for c in ncalls(tr, "get_orders"))
        return ok and has(tr["final"], "180.69"), [f"calls: {names}"]
    tasks.append(Task("chain_2", "find_user -> get_orders(user_id) -> sum the totals (180.69)",
                      t_chain2, "What is the total value of all orders placed by Priya Nair?", h_chain2, c_chain2))

    # 8 chain of 4
    t_chain4 = [
        T("find_employee", "Find an employee by full name; returns employee_id and department_id.", {"name": S}, ["name"]),
        T("get_department", "Get a department by department_id; returns its manager_id and cost center.", {"department_id": S}, ["department_id"]),
        T("get_employee", "Get an employee record by employee_id; returns name, email and office_id.", {"employee_id": S}, ["employee_id"]),
        T("get_office", "Get an office by office_id; returns city and address.", {"office_id": S}, ["office_id"]),
        T("search_directory", "Free-text search over the company directory.", {"query": S}, ["query"]),
    ]

    def h_chain4(name, a, st):
        if name == "find_employee" and str(a.get("name", "")).lower() == "marcus webb":
            return j({"employee_id": "E-5521", "department_id": "D-309"}), False
        if name == "get_department" and a.get("department_id") == "D-309":
            return j({"department_id": "D-309", "manager_id": "E-1047", "cost_center": "CC-8812"}), False
        if name == "get_employee" and a.get("employee_id") == "E-1047":
            return j({"employee_id": "E-1047", "name": "Ingrid Solheim", "office_id": "OFF-77"}), False
        if name == "get_employee" and a.get("employee_id") == "E-5521":
            return j({"employee_id": "E-5521", "name": "Marcus Webb", "office_id": "OFF-12"}), False
        if name == "get_office" and a.get("office_id") == "OFF-77":
            return j({"office_id": "OFF-77", "city": "Tromsø", "address": "Strandgata 9"}), False
        if name == "get_office" and a.get("office_id") == "OFF-12":
            return j({"office_id": "OFF-12", "city": "Lyon", "address": "Rue Garibaldi 4"}), False
        return err("not found / bad id", "ids come from earlier tool results")

    def c_chain4(tr):
        names = [c["name"] for c in ncalls(tr)]
        ok = has(tr["final"], "troms") and not has(tr["final"], "lyon")
        return ok, [f"calls: {names}"]
    tasks.append(Task("chain_4", "4-step dependent chain: employee -> department -> manager -> office city (Tromsø)",
                      t_chain4, "In which city is the office of the manager of Marcus Webb's department?", h_chain4, c_chain4))

    # 9 error recovery
    inv_tools = [T("get_invoice", "Fetch an invoice by its invoice_id.", {"invoice_id": S}, ["invoice_id"]),
                 T("list_invoices", "List invoice ids for a customer.", {"customer": S}, ["customer"])]

    def h_inv(name, a, st):
        if name == "get_invoice":
            iid = str(a.get("invoice_id"))
            if re.fullmatch(r"INV-\d{6}", iid):
                if iid == "INV-483920":
                    return j({"invoice_id": iid, "total": "$1,284.07", "status": "paid"}), False
                return err("invoice not found")
            st["saw_error"] = True
            return err(f"invalid invoice_id '{iid}'", "IDs look like INV-000000: prefix 'INV-' followed by 6 digits")
        return j({"invoices": []}), False

    def c_err(tr):
        cs = ncalls(tr, "get_invoice")
        ok = any(c["args"].get("invoice_id") == "INV-483920" and not c["is_error"] for c in cs)
        errs_seen = sum(1 for c in cs if c["is_error"])
        return ok and has(tr["final"], "1284.07"), [f"get_invoice calls={len(cs)}, errors seen={errs_seen}"]
    tasks.append(Task("error_recovery", "first call returns error+hint (needs INV- prefix); model must retry with corrected id",
                      inv_tools, "How much is invoice number 483920 for?", h_inv, c_err))

    # 10 grounded
    stat = [T("get_server_status", "Get status of a server by hostname.", {"hostname": S}, ["hostname"]),
            T("list_servers", "List all server hostnames.", {}, [])]

    def h_stat(name, a, st):
        if name == "get_server_status" and a.get("hostname") == "api-eu-3":
            return j({"hostname": "api-eu-3", "uptime_days": 41, "version": "7.19.3-rc2", "last_incident": "2026-11-02T04:17Z"}), False
        if name == "list_servers":
            return j({"servers": ["api-eu-1", "api-eu-3", "api-us-2"]}), False
        return err("unknown hostname")
    tasks.append(Task("grounded_answer", "answer must contain exact values only available from tool output",
                      stat, "What software version is api-eu-3 running, and when was its last incident?", h_stat,
                      lambda tr: (any(c["args"].get("hostname") == "api-eu-3" for c in ncalls(tr, "get_server_status")) and has(tr["final"], "7.19.3-rc2", "04:17"),
                                  ["needs '7.19.3-rc2' and '04:17' in answer"])))

    # 11 nested
    ev = T("create_event", "Create a calendar event.", {
        "title": S, "start": {"type": "string", "description": "ISO 8601 local start, e.g. 2026-01-31T09:00"},
        "duration_minutes": I,
        "location": {"type": "object", "properties": {"building": S, "room": S}, "required": ["building", "room"]},
        "attendees": {"type": "array", "items": {"type": "object", "properties": {
            "name": S, "email": S, "required": {"type": "boolean"}}, "required": ["name", "email", "required"]}},
        "reminders_minutes": {"type": "array", "items": I}}, ["title", "start", "duration_minutes", "location", "attendees"])

    def h_ev(name, a, st):
        return j({"status": "created", "event_id": "EVT-90417"}), False

    def c_nested(tr):
        good = []
        for c in ncalls(tr, "create_event"):
            a = c["args"]
            att = {str(x.get("email", "")).lower(): x.get("required") for x in a.get("attendees", []) if isinstance(x, dict)}
            loc = a.get("location") or {}
            if ("design review" in str(a.get("title", "")).lower() and "2026-12-18" in str(a.get("start")) and "14:30" in str(a.get("start"))
                    and a.get("duration_minutes") == 45
                    and str(loc.get("building", "")).lower() == "atlas" and str(loc.get("room", "")).lower() == "4b"
                    and att.get("lena.fischer@example.com") is True and att.get("tom.okafor@example.com") is False
                    and sorted(a.get("reminders_minutes") or []) == [10, 30]):
                good.append(c)
        return bool(good) and has(tr["final"], "EVT-90417"), [f"exact nested match={bool(good)}"]
    tasks.append(Task("nested_args", "nested object (location) + array of objects (attendees) + array of integers",
                      [ev], "Schedule 'Design review' on 2026-12-18 at 14:30 for 45 minutes in building Atlas, room 4B. "
                            "Invite Lena Fischer (lena.fischer@example.com, required) and Tom Okafor (tom.okafor@example.com, optional). "
                            "Add reminders 30 and 10 minutes before.", h_ev, c_nested))

    # 12 system-prompt rule
    t_sys = [T("update_tasks", "Record the plan: the list of steps you are about to do.", {
                  "tasks": {"type": "array", "items": {"type": "object", "properties": {
                      "title": S, "status": {"type": "string", "enum": ["pending", "in_progress", "done"]}}, "required": ["title", "status"]}}}, ["tasks"]),
             T("search_files", "Search file names/contents under the workspace for a text query; returns matching paths.", {"query": S}, ["query"]),
             readf, T("write_file", "Write text to a file.", {"path": S, "content": S}, ["path", "content"])]

    def h_sys(name, a, st):
        if name == "update_tasks":
            return j({"ok": True, "count": len(a.get("tasks", []))}), False
        if name == "search_files":
            return j({"matches": ["docs/policies/data-retention.md"]}), False
        if name == "read_file" and a.get("path") == "docs/policies/data-retention.md":
            return j({"content": "# Data retention\nAudit logs are retained for 2,555 days (7 years) after creation.\nBackups: 35 days."}), False
        return err("no such file", "use a path returned by search_files")

    def c_sys(tr):
        cs = tr["calls"]
        first_ok = bool(cs) and cs[0]["name"] == "update_tasks" and cs[0]["valid"] and len(cs[0]["args"].get("tasks", [])) >= 2
        return first_ok and has(tr["final"], "2555"), [f"first call = {cs[0]['name'] if cs else None}; sequence={[c['name'] for c in cs]}"]
    tasks.append(Task("system_rule", "system prompt requires update_tasks first for multi-step work; then search+read -> 2555 days",
                      t_sys, "Find the document about the data retention policy in the workspace, read it, and tell me how many days audit logs are retained.",
                      h_sys, c_sys,
                      system="You are a careful project assistant with file tools. RULE: for any request that needs more than one step, "
                             "you MUST call update_tasks first (listing your planned steps) before calling any other tool. "
                             "Never invent file paths; use search_files to locate documents."))

    # 13 long tool result
    def h_long(name, a, st):
        if name == "read_file" and a.get("path") == "/srv/app/config/settings.py":
            return SETTINGS_FILE, False
        return err(f"ENOENT: {a.get('path')}")

    def c_long(tr):
        ok = any(c["args"].get("path") == "/srv/app/config/settings.py" for c in ncalls(tr, "read_file"))
        return ok and has(tr["final"], "7340"), ["read_file called" if ok else "file not read"]
    tasks.append(Task("long_tool_result", "~3k-token read_file result; value sits in the middle among near-duplicate keys (7340)",
                      [readf], "What is the value of max_retry_backoff_ms in /srv/app/config/settings.py? Use the tools to look.", h_long, c_long))

    return tasks


# --------------------------------------------------------------------------- agent loop

def run_task(task: Task, model: str, opts: dict, think, timeout: float, keep_alive: str, verbose: bool) -> dict:
    handler_state: dict = {}
    tools_by_name = {t["function"]["name"]: t["function"] for t in task.tools}
    msgs = []
    if task.system:
        msgs.append({"role": "system", "content": task.system})
    msgs.append({"role": "user", "content": task.user})
    trace = {"calls": [], "final": None}
    rec = {"task": task.name, "desc": task.desc, "pass": False, "notes": [], "turns": 0, "tool_calls": 0,
           "malformed": {"unknown_tool": 0, "missing_required": 0, "wrong_type": 0, "args_not_object": 0, "text_tool_call": 0},
           "empty_answer": False, "out_tokens": 0, "think_tokens_est": 0, "prompt_tokens": 0, "wall_s": 0.0,
           "error": None, "parallel": None, "transcript": [], "turn_rates": []}
    t_start = time.perf_counter()
    max_per_turn = 0
    if verbose:
        print(f"\n--- [{model}] task {task.name}: {task.user[:100]}", flush=True)
    try:
        for step in range(MAX_STEPS):
            payload = {"model": model, "messages": msgs, "tools": task.tools, "options": opts, "keep_alive": keep_alive}
            if think is not None:
                payload["think"] = think
            res = chat_stream(payload, timeout)
            rec["turns"] += 1
            st = res["stats"]
            ev = st.get("eval_count") or 0
            rec["out_tokens"] += ev
            rec["prompt_tokens"] += st.get("prompt_eval_count") or 0
            if ev:
                body_chars = len(res["thinking"]) + len(res["content"]) + sum(len(j(tc)) for tc in res["tool_calls"])
                if body_chars:
                    rec["think_tokens_est"] += int(ev * len(res["thinking"]) / body_chars)
            r = rate(ev, st.get("eval_duration"))
            if r and ev >= 20:
                rec["turn_rates"].append(r)
            turn = {"turn": step + 1, "thinking": res["thinking"][:2000], "content": res["content"],
                    "tool_calls": [], "done_reason": res["done_reason"], "eval_count": ev,
                    "prompt_eval_count": st.get("prompt_eval_count"), "wall_s": round(res["wall"], 2)}
            if verbose:
                if res["thinking"]:
                    print(f"  [think {len(res['thinking'])}ch] {res['thinking'][:300].strip()!r}...")
                if res["content"]:
                    print(f"  [assistant] {res['content'][:600]}")
            tcs = res["tool_calls"]
            if not tcs:
                text = res["content"].strip()
                if TEXT_CALL_RE.search(res["content"]):
                    rec["malformed"]["text_tool_call"] += 1
                    rec["notes"].append("tool call written as text in content")
                if not text:
                    rec["empty_answer"] = True
                trace["final"] = text
                rec["transcript"].append(turn)
                break
            max_per_turn = max(max_per_turn, len(tcs))
            msgs.append({"role": "assistant", "content": res["content"], **({"thinking": res["thinking"]} if res["thinking"] else {}),
                         "tool_calls": tcs})
            for tc in tcs:
                fn = tc.get("function") or {}
                name, args = fn.get("name"), fn.get("arguments")
                issues = []
                rec["tool_calls"] += 1
                if name not in tools_by_name:
                    issues.append(("unknown_tool", f"unknown tool '{name}'. Available tools: {', '.join(tools_by_name)}"))
                elif not isinstance(args, dict):
                    issues.append(("args_not_object", "arguments must be a JSON object"))
                else:
                    issues += validate(args, tools_by_name[name]["parameters"])
                for kind, _ in issues:
                    rec["malformed"][kind] += 1
                is_error = False
                if issues:
                    out, is_error = j({"error": "invalid tool call: " + "; ".join(m for _, m in issues)}), True
                else:
                    out, is_error = task.handler(name, args, handler_state)
                trace["calls"].append({"turn": step + 1, "name": name, "args": args if isinstance(args, dict) else {"_raw": args},
                                       "valid": not issues, "issues": [m for _, m in issues], "result": out, "is_error": is_error})
                turn["tool_calls"].append({"name": name, "arguments": args, "valid": not issues, "issues": [m for _, m in issues],
                                           "result": out[:300] + (f"...[{len(out)} chars]" if len(out) > 300 else ""), "is_error": is_error})
                tm = {"role": "tool", "tool_name": name or "", "content": out}
                if tc.get("id"):
                    tm["tool_call_id"] = tc["id"]
                msgs.append(tm)
                if verbose:
                    print(f"  [call] {name}({j(args)[:200]}){'  <INVALID: ' + '; '.join(m for _, m in issues) + '>' if issues else ''}")
                    print(f"  [result{' ERROR' if is_error else ''}] {out[:200]}{'...' if len(out) > 200 else ''}")
            rec["transcript"].append(turn)
        else:
            rec["notes"].append(f"no final answer after {MAX_STEPS} steps")
        finished = trace["final"] is not None
        if not finished:
            trace["final"] = ""
        ok, why = task.checker(trace)
        rec["pass"] = bool(ok) and finished and not rec["empty_answer"]
        rec["notes"] += why
    except BenchError as e:
        rec["error"] = str(e)
        rec["notes"].append(f"ERROR: {e}")
    except Exception as e:  # keep going on harness/model oddities
        rec["error"] = f"{type(e).__name__}: {e}"
        rec["notes"].append(f"ERROR: {rec['error']}")
    rec["wall_s"] = round(time.perf_counter() - t_start, 2)
    rec["final"] = trace["final"]
    rec["calls"] = [{"name": c["name"], "args": c["args"], "valid": c["valid"], "is_error": c["is_error"]} for c in trace["calls"]]
    rec["malformed_total"] = sum(rec["malformed"].values())
    if task.name == "two_lookups" and len(ncalls(trace, "get_weather")) >= 2:
        rec["parallel"] = "parallel" if max_per_turn >= 2 else "sequential"
    if task.name == "error_recovery":
        rec["recovered_after_error"] = bool(handler_state.get("saw_error")) and rec["pass"]
    if verbose:
        print(f"  [final] {(trace['final'] or '')[:400]}")
        print(f"  => {'PASS' if rec['pass'] else 'FAIL'}  ({'; '.join(rec['notes'])})  turns={rec['turns']} wall={rec['wall_s']}s", flush=True)
    return rec


# --------------------------------------------------------------------------- speed tests

WORDS = ("the of and a to in is you that it he was for on are as with his they at be this from have or by one had not but what all "
         "were when we there can an your which their said if do will each about how up out them then she many some so these would other "
         "into has more her two like him see time could no make than first been its who now people my made over did down only way find "
         "use may water long little very after words called just where most know river harbor engine lantern copper meadow signal "
         "window ledger granite orchard velvet compass thunder marble ribbon tunnel pepper anchor glacier mosaic quarry saddle trellis").split()


def make_long_prompt(nonce: int, target_chars: int) -> tuple[str, str]:
    rng = random.Random(nonce)
    code = f"{rng.choice('QXZKW')}{rng.choice('QXZKW')}-{rng.randint(1000, 9999)}-{rng.choice('ABCDEFGH')}"
    paras, total, needle_at = [], 0, target_chars * 0.55
    placed = False
    while total < target_chars:
        sents = []
        for _ in range(rng.randint(4, 7)):
            w = [rng.choice(WORDS) for _ in range(rng.randint(8, 16))]
            sents.append(w[0].capitalize() + " " + " ".join(w[1:]) + ".")
        p = " ".join(sents)
        if not placed and total > needle_at:
            p += f" Note for the record: the access code for vault 7 is {code}."
            placed = True
        paras.append(p)
        total += len(p) + 2
    return "\n\n".join(paras), code


def speed_tests(model, opts, think, timeout, keep_alive, ctx, target_chars, verbose, speed_tokens=512) -> dict:
    out = {"short": None, "long": None, "cache": None, "errors": []}
    base = {"model": model, "options": dict(opts, num_predict=speed_tokens), "keep_alive": keep_alive}
    if think is not None:
        base["think"] = think

    def one(messages, extra_opts=None):
        p = dict(base, messages=messages)
        if extra_opts:
            p["options"] = dict(p["options"], **extra_opts)
        r = chat_stream(p, timeout)
        s = r["stats"]
        return r, {
            "ttft_s": r["ttft"], "ttft_content_s": r["ttft_content"], "wall_s": r["wall"],
            "gen_tps": rate(s.get("eval_count"), s.get("eval_duration")),
            "prompt_tps": rate((s.get("prompt_eval_count") or 0) - (s.get("prompt_eval_cached_count") or 0), s.get("prompt_eval_duration")),
            "prompt_eval_count": s.get("prompt_eval_count"), "prompt_eval_cached_count": s.get("prompt_eval_cached_count"),
            "prompt_eval_duration_s": (s.get("prompt_eval_duration") or 0) / 1e9, "eval_count": s.get("eval_count"),
            "load_duration_s": (s.get("load_duration") or 0) / 1e9, "done_reason": r["done_reason"],
        }

    try:
        r, m = one([{"role": "user", "content": "Explain in about 150 words how a hash table handles collisions."}])
        out["short"] = m
    except BenchError as e:
        out["errors"].append(f"short: {e}")
    try:
        nonce = random.randint(1, 10**9)
        filler, code = make_long_prompt(nonce, target_chars)
        user1 = filler + "\n\nBased only on the text above, what is the access code for vault 7? Answer with the code only."
        msgs = [{"role": "user", "content": user1}]
        r1, m1 = one(msgs)
        m1["found_needle"] = has(r1["content"] + r1["thinking"], code)
        m1["answered_content"] = has(r1["content"], code)
        out["long"] = m1
        if m1["prompt_eval_count"] and m1["prompt_eval_count"] > ctx * 0.95:
            out["errors"].append(f"long prompt ({m1['prompt_eval_count']} tok) hit num_ctx={ctx}: truncation possible")
        # cache reuse: same conversation + one short extra turn
        a = {"role": "assistant", "content": r1["content"]}
        if r1["thinking"]:
            a["thinking"] = r1["thinking"]
        msgs2 = msgs + [a, {"role": "user", "content": "Thanks. Now repeat just the last two characters of that code."}]
        r2, m2 = one(msgs2, {"num_predict": 64})
        c1, c2 = m1["prompt_eval_cached_count"], m2["prompt_eval_cached_count"]
        d1, d2 = m1["prompt_eval_duration_s"], m2["prompt_eval_duration_s"]
        n1, n2 = m1["prompt_eval_count"] or 0, m2["prompt_eval_count"] or 0
        if c2 is not None:
            reuse = c2 >= 0.5 * max(n1, 1)
            basis = f"cached_count={c2} of first-request prompt {n1}"
        else:
            reuse = d1 > 0 and d2 < 0.5 * d1
            basis = "prompt_eval_cached_count absent; judged by prompt_eval_duration"
        out["cache"] = {"first": m1, "second": m2, "reuse": bool(reuse), "basis": basis,
                        "dur_ratio_second_over_first": (d2 / d1) if d1 else None,
                        "first_cached": c1, "second_cached": c2}
    except BenchError as e:
        out["errors"].append(f"long/cache: {e}")
    return out


# --------------------------------------------------------------------------- per-model run

def run_model(name, args, tasks, sink, run_speed, run_tasks) -> dict:
    res = {"model": name, "load": {}, "speed": [], "tasks": [], "think": None, "errors": [], "total_wall_s": 0.0, "partial": True}
    sink.append(res)
    t_model = time.perf_counter()
    opts = {"num_ctx": args.ctx, "temperature": args.temperature, "seed": args.seed}
    try:
        if API == "openai":
            return run_model_openai(name, args, tasks, res, opts, run_speed, run_tasks, t_model)
        info = http_json("POST", "/api/show", {"model": name}, timeout=30)
        arch = (info.get("model_info") or {}).get("general.architecture")
        res["info"] = {"details": info.get("details"), "capabilities": info.get("capabilities"),
                       "thinking": info.get("thinking"), "native_context": (info.get("model_info") or {}).get(f"{arch}.context_length")}
        think, why = think_mapping(info, args.think)
        res["think"] = {"requested": args.think, "sent": think, "why": why}
        print(f"[{name}] think -> {think!r} ({why})", file=sys.stderr, flush=True)
        if args.ctx > 0 and res["info"]["native_context"] and args.ctx > res["info"]["native_context"]:
            res["errors"].append(f"--ctx {args.ctx} exceeds the model's native context {res['info']['native_context']}")

        # ---- load
        others = [m["name"] for m in ps_models() if m["name"] != name]
        if others:
            res["load"]["note_other_models_resident"] = others
        if not unload(name):
            res["errors"].append("could not confirm unload before cold load")
        t0 = time.perf_counter()
        lr = http_json("POST", "/api/chat", {"model": name, "messages": [], "stream": False, "keep_alive": args.keep_alive,
                                             "options": {"num_ctx": args.ctx}}, timeout=args.timeout)
        res["load"]["cold_load_s"] = round(time.perf_counter() - t0, 3)
        res["load"]["server_load_duration_s"] = round((lr.get("load_duration") or 0) / 1e9, 3)
        res["load"]["note"] = "cold = not resident in Ollama; the OS page cache for the model file may still be warm"
        ps = find_ps(name)
        if ps:
            size, vram = ps.get("size", 0), ps.get("size_vram", 0)
            res["load"].update({"size_bytes": size, "size_vram_bytes": vram, "size_gb": round(size / 1e9, 2),
                                "size_vram_gb": round(vram / 1e9, 2), "partly_on_cpu": vram < size,
                                "context_length": ps.get("context_length")})
        else:
            res["errors"].append("model not listed in /api/ps after load")
        rss, rss_note = runner_rss_mb()
        res["load"]["runner_rss_mb"] = round(rss, 1) if rss else None
        res["load"]["runner_rss_note"] = rss_note
        print(f"[{name}] cold load {res['load']['cold_load_s']}s, size {res['load'].get('size_gb')} GB "
              f"(vram {res['load'].get('size_vram_gb')}), cpu-split={res['load'].get('partly_on_cpu')}", file=sys.stderr, flush=True)

        # ---- speed
        if run_speed:
            for i in range(args.runs):
                print(f"[{name}] speed run {i + 1}/{args.runs} ...", file=sys.stderr, flush=True)
                s = speed_tests(name, opts, think, args.timeout, args.keep_alive, args.ctx, args.long_chars, args.verbose, args.speed_tokens)
                res["speed"].append(s)
                if args.verbose:
                    print(json.dumps(s, indent=1, default=str)[:1800])

        # ---- tasks
        if run_tasks:
            for i in range(args.runs):
                for t in tasks:
                    print(f"[{name}] task {t.name} (run {i + 1}) ...", file=sys.stderr, end=" ", flush=True)
                    rec = run_task(t, name, dict(opts, num_predict=args.max_tokens), think, args.timeout, args.keep_alive, args.verbose)
                    rec["run"] = i + 1
                    res["tasks"].append(rec)
                    print("PASS" if rec["pass"] else "FAIL", f"{rec['wall_s']}s", file=sys.stderr, flush=True)
        res["partial"] = False
    except KeyboardInterrupt:
        res["errors"].append("interrupted (Ctrl-C)")
        raise
    except BenchError as e:
        res["errors"].append(str(e))
    finally:
        res["total_wall_s"] = round(time.perf_counter() - t_model, 1)
        try:
            unload(name)
        except Exception:
            pass
    return res


def process_memory_mb(pattern: str) -> float | None:
    """Largest RSS among processes whose command line contains `pattern` (rough: GPU buffers may not be counted)."""
    try:
        txt = subprocess.run(["ps", "-axo", "rss=,command="], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return None
    best = None
    for line in txt.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit() and pattern in parts[1] and "bench.py" not in parts[1]:
            best = max(best or 0, int(parts[0]) / 1024)
    return best


def run_model_openai(name, args, tasks, res, opts, run_speed, run_tasks, t_model) -> dict:
    """Same measurements through an OpenAI-compatible server. Load/unload and exact memory are the server's business."""
    think = None if args.think == "off" else args.think
    res["think"] = {"requested": args.think, "sent": think, "why": "openai api: sent as reasoning_effort"}
    res["info"] = {"api": "openai", "base": BASE}
    try:
        t0 = time.perf_counter()
        chat_stream({"model": name, "messages": [{"role": "user", "content": "Say OK."}], "options": {"num_predict": 8}, "think": think}, args.timeout)
        res["load"]["cold_load_s"] = round(time.perf_counter() - t0, 3)
        res["load"]["note"] = "time of a first tiny request (includes load if the server had not loaded the model)"
        if args.mem_process:
            mb = process_memory_mb(args.mem_process)
            res["load"]["runner_rss_mb"] = round(mb, 1) if mb else None
            res["load"]["size_gb"] = round(mb / 1024, 2) if mb else None
        if run_speed:
            for i in range(args.runs):
                print(f"[{name}] speed run {i + 1}/{args.runs} ...", file=sys.stderr, flush=True)
                res["speed"].append(speed_tests(name, opts, think, args.timeout, args.keep_alive, args.ctx, args.long_chars, args.verbose, args.speed_tokens))
        if run_tasks:
            for i in range(args.runs):
                for t in tasks:
                    print(f"[{name}] task {t.name} (run {i + 1}) ...", file=sys.stderr, end=" ", flush=True)
                    rec = run_task(t, name, dict(opts, num_predict=args.max_tokens), think, args.timeout, args.keep_alive, args.verbose)
                    rec["run"] = i + 1
                    res["tasks"].append(rec)
                    print("PASS" if rec["pass"] else "FAIL", f"{rec['wall_s']}s", file=sys.stderr, flush=True)
        if args.mem_process:
            mb = process_memory_mb(args.mem_process)
            res["load"]["runner_rss_after_mb"] = round(mb, 1) if mb else None
        res["partial"] = False
    except BenchError as e:
        res["errors"].append(str(e))
    finally:
        res["total_wall_s"] = round(time.perf_counter() - t_model, 1)
    return res


# --------------------------------------------------------------------------- summary

def med(xs):
    xs = [x for x in xs if x]
    return statistics.median(xs) if xs else None


def summarize(res: dict) -> dict:
    tk = res["tasks"]
    sp = res["speed"]
    gen = [s["short"]["gen_tps"] for s in sp if s.get("short")] + [s["long"]["gen_tps"] for s in sp if s.get("long")]
    for t in tk:
        gen += t.get("turn_rates", [])
    cache = [s["cache"] for s in sp if s.get("cache")]
    return {
        "model": res["model"],
        "pass": f"{sum(t['pass'] for t in tk)}/{len(tk)}" if tk else "-",
        "malformed": sum(t["malformed_total"] for t in tk) if tk else None,
        "gen_tps": med(gen),
        "prompt_tps": med([s["long"]["prompt_tps"] for s in sp if s.get("long")]),
        "ttft_short": med([s["short"]["ttft_s"] for s in sp if s.get("short")]),
        "ttft_long": med([s["long"]["ttft_s"] for s in sp if s.get("long")]),
        "load_s": res["load"].get("cold_load_s"),
        "mem_gb": res["load"].get("size_gb"),
        "cpu_split": res["load"].get("partly_on_cpu"),
        "cache": ("yes" if all(c["reuse"] for c in cache) else "NO") if cache else "-",
        "wall_s": res["total_wall_s"],
    }


def fmt(x, nd=1, suf=""):
    return "-" if x is None else f"{x:.{nd}f}{suf}"


def print_table(rows: list[dict], skipped: list[str]):
    hdr = ["model", "pass", "malf", "gen t/s", "prompt t/s", "TTFT s/l", "load s", "mem GB", "cache", "wall s"]
    body = []
    for r in rows:
        mem = fmt(r["mem_gb"], 2) + (" (CPU split)" if r["cpu_split"] else "")
        body.append([r["model"], r["pass"], "-" if r["malformed"] is None else str(r["malformed"]), fmt(r["gen_tps"]),
                     fmt(r["prompt_tps"], 0), f"{fmt(r['ttft_short'], 2)}/{fmt(r['ttft_long'], 2)}",
                     fmt(r["load_s"], 2), mem, r["cache"], fmt(r["wall_s"], 0)])
    w = [max(len(h), *(len(b[i]) for b in body)) if body else len(h) for i, h in enumerate(hdr)]
    line = lambda cells: "  ".join(c.ljust(w[i]) for i, c in enumerate(cells))
    print()
    print(line(hdr))
    print("  ".join("-" * x for x in w))
    for b in body:
        print(line(b))
    for s in skipped:
        print(f"(skipped, not installed: {s})")
    print()


def print_task_matrix(results: list[dict]):
    names = []
    for r in results:
        for t in r["tasks"]:
            if t["task"] not in names:
                names.append(t["task"])
    if not names:
        return
    print("Per-task (P=pass F=fail, turns, calls, malformed):")
    for n in names:
        cells = []
        for r in results:
            ts = [t for t in r["tasks"] if t["task"] == n]
            if ts:
                p = sum(t["pass"] for t in ts)
                cells.append(f"{r['model']}: {p}/{len(ts)} t={ts[0]['turns']} c={ts[0]['tool_calls']} m={ts[0]['malformed_total']}"
                             + (f" [{ts[0]['parallel']}]" if ts[0].get("parallel") else ""))
        print(f"  {n:<20} " + " | ".join(cells))
    print()


def main():
    ap = argparse.ArgumentParser(description="Benchmark Ollama models for agentic tool calling (never pulls/deletes models).")
    ap.add_argument("models", nargs="+")
    ap.add_argument("--ctx", type=int, default=32768, help="num_ctx (default 32768)")
    ap.add_argument("--think", default="low", help="off|low|medium|high (mapped to what each model accepts)")
    ap.add_argument("--out", default=None, help="write full JSON results here")
    ap.add_argument("--only", default=None, help="comma list: speed, tools, or task names (e.g. chain_2,error_recovery)")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--temperature", type=float, default=0.6)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--timeout", type=float, default=300.0, help="per-request timeout seconds")
    ap.add_argument("--max-tokens", type=int, default=3072, help="num_predict per agent turn")
    ap.add_argument("--keep-alive", default="10m")
    ap.add_argument("--long-chars", type=int, default=27000, help="size of the long speed prompt in characters (~6k tokens)")
    ap.add_argument("--speed-tokens", type=int, default=512, help="num_predict for the speed tests")
    ap.add_argument("--verbose", "-v", action="store_true", help="print every transcript")
    ap.add_argument("--api", choices=["ollama", "openai"], default="ollama", help="server API to talk to")
    ap.add_argument("--base", default=None, help="server base URL (default http://127.0.0.1:11434, or :8000 for --api openai)")
    ap.add_argument("--api-key", default="", help="bearer token for --api openai")
    ap.add_argument("--mem-process", default="", help="--api openai: report the RSS of the process whose command contains this text")
    ap.add_argument("--list-tasks", action="store_true")
    args = ap.parse_args()
    global BASE, API, API_KEY
    API, API_KEY = args.api, args.api_key
    BASE = (args.base or ("http://127.0.0.1:8000" if API == "openai" else BASE)).rstrip("/")

    tasks = make_tasks()
    if args.list_tasks:
        for t in tasks:
            print(f"{t.name:<20} {t.desc}")
        return 0
    only = {x.strip() for x in args.only.split(",")} if args.only else None
    known = {t.name for t in tasks} | {"speed", "tools", "load"}
    if only and not only <= known:
        ap.error(f"unknown --only items: {sorted(only - known)}; known: {sorted(known)}")
    run_speed = only is None or "speed" in only
    if only is None or "tools" in only:
        sel = tasks
    else:
        sel = [t for t in tasks if t.name in only]
    run_tasks = bool(sel)

    if API == "openai":
        try:
            req = urllib.request.Request(BASE + "/v1/models", headers={"Authorization": "Bearer " + API_KEY} if API_KEY else {})
            with urllib.request.urlopen(req, timeout=30) as r:
                have = {m["id"] for m in json.loads(r.read().decode()).get("data", [])}
        except Exception as e:
            print(f"OpenAI-compatible server unreachable at {BASE}: {e}", file=sys.stderr)
            return 2
        ver = "openai-api"
    else:
        try:
            have = installed_models()
        except BenchError as e:
            print(f"Ollama server unreachable: {e}", file=sys.stderr)
            return 2
        try:
            ver = http_json("GET", "/api/version").get("version")
        except BenchError:
            ver = None

    results, skipped = [], []
    t_all = time.perf_counter()
    try:
        for m in args.models:
            real = resolve_installed(m, have)
            if not real:
                print(f"[{m}] NOT INSTALLED -> skipped (this script never pulls models)", file=sys.stderr)
                skipped.append(m)
                continue
            run_model(real, args, sel, results, run_speed, run_tasks)
    except KeyboardInterrupt:
        print("\nInterrupted: printing partial results.", file=sys.stderr)
    finally:
        rows = [summarize(r) for r in results]
        print_table(rows, skipped)
        print_task_matrix(results)
        if args.out:
            doc = {"meta": {"ollama_version": ver, "ctx": args.ctx, "think": args.think, "temperature": args.temperature,
                            "seed": args.seed, "runs": args.runs, "timeout": args.timeout, "max_tokens": args.max_tokens,
                            "date": time.strftime("%Y-%m-%d %H:%M:%S"), "total_wall_s": round(time.perf_counter() - t_all, 1),
                            "skipped_not_installed": skipped, "tasks": [{"name": t.name, "desc": t.desc} for t in tasks]},
                   "summary": rows, "models": results}
            with open(args.out, "w") as f:
                json.dump(doc, f, indent=2, default=str, ensure_ascii=False)
            print(f"Full results written to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
