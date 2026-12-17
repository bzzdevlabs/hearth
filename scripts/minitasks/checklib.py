"""Shared helper for the hidden checkers: named checks with a time limit each, JSON result."""
import json, signal, sys, traceback


class Checks:
    def __init__(self, task):
        self.task, self.items = task, []

    def check(self, name, fn, seconds=10):
        def alarm(*_): raise TimeoutError("timed out")
        signal.signal(signal.SIGALRM, alarm); signal.alarm(seconds)
        try:
            ok = fn(); ok = True if ok is None else bool(ok); why = "" if ok else "returned false"
        except BaseException as e:  # noqa: a failing check must never stop the run
            ok, why = False, f"{type(e).__name__}: {str(e)[:160]}"
        finally:
            signal.alarm(0)
        self.items.append({"name": name, "ok": ok, "why": why})

    def raises(self, exc, fn, *a, **k):
        try: fn(*a, **k)
        except exc: return True
        except Exception as e: raise AssertionError(f"raised {type(e).__name__} instead of {exc.__name__}")
        raise AssertionError(f"did not raise {exc.__name__}")

    def finish(self):
        res = {"task": self.task, "passed": sum(i["ok"] for i in self.items), "total": len(self.items),
               "failed": [f'{i["name"]} -> {i["why"]}' for i in self.items if not i["ok"]]}
        if "--json" in sys.argv: json.dump(res, open(sys.argv[sys.argv.index("--json") + 1], "w"), indent=1)
        for f in res["failed"]: print("FAIL", f)
        print(f'{res["passed"]}/{res["total"]} checks passed')
        return res


def eq(a, b):
    if a != b: raise AssertionError(f"got {a!r}, expected {b!r}")
    return True
