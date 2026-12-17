"""Reference solution for the calc task: a small Pratt-style recursive-descent evaluator."""
import math
import re


class CalcError(Exception): pass
class CalcSyntaxError(CalcError): pass
class CalcNameError(CalcError): pass
class CalcArgumentError(CalcError): pass
class CalcMathError(CalcError): pass


TOKEN = re.compile(r"\s*(?:(\d+\.\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?|\d+[eE][+-]?\d+)|(\d+)|([A-Za-z_][A-Za-z0-9_]*)|(\*\*|//|==|!=|<=|>=|[-+*/%()<>,]))")
ARITY = {"abs": (1, 1), "round": (1, 2), "sqrt": (1, 1), "min": (1, None), "max": (1, None), "if": (3, 3)}
WORDS = {"and", "or", "not", "true", "false"}


def tokenize(text):
    out, pos = [], 0
    text = text.rstrip()
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m or m.end() == pos: raise CalcSyntaxError(f"unexpected character at {pos}")
        if m.group(1) is not None: out.append(("num", float(m.group(1))))
        elif m.group(2) is not None: out.append(("num", int(m.group(2))))
        elif m.group(3) is not None: out.append(("op" if m.group(3) in ("and", "or", "not") else "name", m.group(3)))
        else: out.append(("op", m.group(4)))
        pos = m.end()
    return out


class Parser:
    def __init__(self, text, variables):
        self.toks, self.i, self.vars = tokenize(text), 0, variables or {}

    def peek(self): return self.toks[self.i] if self.i < len(self.toks) else (None, None)
    def take(self): t = self.peek(); self.i += 1; return t
    def at(self, *ops): k, v = self.peek(); return k == "op" and v in ops
    def expect(self, op):
        if not self.at(op): raise CalcSyntaxError(f"expected {op}")
        self.i += 1

    # Each parse method takes `live`: when False the sub-expression is parsed but not evaluated (short circuit, if()).
    def or_(self, live):
        v = self.and_(live)
        while self.at("or"):
            self.i += 1; left = live and bool(v); r = self.and_(live and not left)
            if live: v = left or bool(r)
        return v

    def and_(self, live):
        v = self.not_(live)
        while self.at("and"):
            self.i += 1; left = live and bool(v); r = self.not_(live and left)
            if live: v = left and bool(r)
        return v

    def not_(self, live):
        if self.at("not"):
            self.i += 1; v = self.not_(live); return (not v) if live else None
        return self.compare(live)

    def compare(self, live):
        left = self.sum(live)
        if not self.at("==", "!=", "<", "<=", ">", ">="): return left
        result = True
        while self.at("==", "!=", "<", "<=", ">", ">="):
            op = self.take()[1]; right = self.sum(live and result)
            if live and result:
                result = {"==": left == right, "!=": left != right, "<": left < right, "<=": left <= right, ">": left > right, ">=": left >= right}[op]
            left = right
        return result if live else None

    def sum(self, live):
        v = self.term(live)
        while self.at("+", "-"):
            op = self.take()[1]; r = self.term(live)
            if live: v = v + r if op == "+" else v - r
        return v

    def term(self, live):
        v = self.unary(live)
        while self.at("*", "/", "//", "%"):
            op = self.take()[1]; r = self.unary(live)
            if live:
                if op != "*" and r == 0: raise CalcMathError("division by zero")
                v = v * r if op == "*" else v / r if op == "/" else v // r if op == "//" else v % r
        return v

    def unary(self, live):
        if self.at("-", "+"):
            op = self.take()[1]; v = self.unary(live)
            return None if not live else (-v if op == "-" else +v)
        return self.power(live)

    def power(self, live):
        base = self.atom(live)
        if self.at("**"):
            self.i += 1; exp = self.unary(live)
            if live:
                try: base = base ** exp
                except ZeroDivisionError: raise CalcMathError("zero to a negative power")
                except OverflowError: raise CalcMathError("result too large")
                if isinstance(base, complex): raise CalcMathError("result is not a real number")
        return base

    def atom(self, live):
        kind, val = self.take()
        if kind == "num": return val
        if kind == "op" and val == "(":
            v = self.or_(live); self.expect(")"); return v
        if kind == "name":
            if self.at("("): return self.call(val, live)
            if val == "true": return True
            if val == "false": return False
            if not live: return None
            if val in self.vars: return self.vars[val]
            if val == "pi": return math.pi
            if val == "e": return math.e
            raise CalcNameError(f"unknown name {val}")
        raise CalcSyntaxError("unexpected end of expression" if kind is None else f"unexpected {val}")

    def call(self, name, live):
        self.i += 1
        if name == "if":
            args = []
            if not self.at(")"):
                args.append(self.or_(live))
                while self.at(","):
                    self.i += 1
                    chosen = live and len(args) < 3 and (bool(args[0]) if len(args) == 1 else not bool(args[0]))
                    args.append(self.or_(chosen))
            self.expect(")")
            if len(args) != 3: raise CalcArgumentError("if takes 3 arguments")
            return (args[1] if args[0] else args[2]) if live else None
        args = []
        if not self.at(")"):
            args.append(self.or_(live))
            while self.at(","): self.i += 1; args.append(self.or_(live))
        self.expect(")")
        if name not in ARITY: raise CalcNameError(f"unknown function {name}")
        lo, hi = ARITY[name]
        if len(args) < lo or (hi is not None and len(args) > hi): raise CalcArgumentError(f"{name}: wrong number of arguments")
        if not live: return None
        if name == "sqrt":
            if args[0] < 0: raise CalcMathError("sqrt of a negative number")
            return math.sqrt(args[0])
        if name in ("min", "max"): return (min if name == "min" else max)(args)
        return {"abs": abs, "round": round}[name](*args)


def evaluate(expression, variables=None):
    if not isinstance(expression, str): raise CalcSyntaxError("expression must be a string")
    p = Parser(expression, variables)
    if not p.toks: raise CalcSyntaxError("empty expression")
    v = p.or_(True)
    if p.i != len(p.toks): raise CalcSyntaxError("unexpected text after expression")
    return v
