"""Relex parser: expression text -> IR (a JSON tree), and IR -> canonical text.

Lenient in, canonical out: ``and``/``or``/``not``, ``===``/``!==``, ``None``/``nil``/``undefined``, ``True``/``False``
and single or double quotes are accepted; ``unparse`` prints the canonical spelling. Devices never parse: they get
the IR (SPEC.md, "IR").
"""

from __future__ import annotations

import json
import re

UNIT = {"s": 1000, "m": 60_000, "h": 3_600_000, "d": 86_400_000, "w": 604_800_000}
CMP = ("==", "!=", "<", "<=", ">", ">=")
_WS = re.compile(r"\s")
_DIGIT = re.compile(r"[0-9]")
_IDSTART = re.compile(r"[A-Za-z_]")
_IDCHAR = re.compile(r"[A-Za-z0-9_]")


class ParseError(Exception):
    def __init__(self, msg: str, pos: int):
        super().__init__(msg)
        self.pos = pos


def _at(src, i):
    return src[i] if i < len(src) else ""


def lex(src: str) -> list:
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if _WS.match(c):
            i += 1
            continue
        if _DIGIT.match(c) or (c == "." and _DIGIT.match(_at(src, i + 1))):
            j = i
            while _at(src, j) and (_DIGIT.match(_at(src, j)) or _at(src, j) == "_"):
                j += 1
            if _at(src, j) == "." and _DIGIT.match(_at(src, j + 1)):
                j += 1
                while _at(src, j) and _DIGIT.match(_at(src, j)):
                    j += 1
            text = src[i:j].replace("_", "")
            value = float(text) if text not in ("", ".") else 0.0
            u = _at(src, j)
            if u and u in UNIT and not _IDCHAR.match(_at(src, j + 1)):
                out.append({"t": "num", "v": value * UNIT[u], "dur": True, "unit": u, "pos": i})
                j += 1
            elif u and _IDSTART.match(u):
                raise ParseError('"%s…" is not a number. Durations are a number and one unit: 90s, 15m, 2h, 3d, 2w'
                                 % src[i:j + 1], i)
            else:
                out.append({"t": "num", "v": value, "pos": i})
            i = j
            continue
        if c in ("'", '"'):
            j = i + 1
            s = ""
            while j < n and src[j] != c:
                if src[j] == "\\" and j + 1 < n:
                    j += 1
                s += src[j]
                j += 1
            if j >= n:
                raise ParseError("a string is not closed", i)
            out.append({"t": "str", "v": s, "pos": i})
            i = j + 1
            continue
        if _IDSTART.match(c):
            j = i
            while j < n and _IDCHAR.match(src[j]):
                j += 1
            out.append({"t": "id", "v": src[i:j], "pos": i})
            i = j
            continue
        three, two = src[i:i + 3], src[i:i + 2]
        if three in ("===", "!=="):
            out.append({"t": "op", "v": three[:2], "pos": i})
            i += 3
            continue
        if two in ("==", "!=", "<=", ">=", "&&", "||", "??"):
            out.append({"t": "op", "v": two, "pos": i})
            i += 2
            continue
        if c in "+-*/%<>!?:.,()[]{}":
            out.append({"t": "op", "v": c, "pos": i})
            i += 1
            continue
        if c == "=":
            raise ParseError('"=" is not an operator here. Compare with "=="', i)
        raise ParseError('unexpected character "%s"' % c, i)
    out.append({"t": "end", "pos": n})
    return out


def parse(src) -> object:
    """Expression text -> IR. Raises ParseError with a position."""
    toks = lex(str(src))
    p = [0]

    def peek():
        return toks[p[0]]

    def is_op(v):
        t = peek()
        return t["t"] == "op" and t["v"] == v

    def is_word(v):
        t = peek()
        return t["t"] == "id" and t["v"] == v

    def err(msg):
        raise ParseError(msg, peek()["pos"])

    def eat(v):
        if not is_op(v):
            t = peek()
            err('expected "%s"' % v + ("" if t["t"] == "end" else ' before "%s"' % t["v"]))
        p[0] += 1

    def ternary():
        c = coalesce()
        if is_op("?"):
            p[0] += 1
            a = ternary()
            eat(":")
            b = ternary()
            return ["?:", c, a, b]
        return c

    def coalesce():
        l = orr()
        while is_op("??"):
            p[0] += 1
            l = ["??", l, orr()]
        return l

    def orr():
        l = andd()
        while is_op("||") or is_word("or"):
            p[0] += 1
            l = ["||", l, andd()]
        return l

    def andd():
        l = nott()
        while is_op("&&") or is_word("and"):
            p[0] += 1
            l = ["&&", l, nott()]
        return l

    def nott():
        if is_word("not"):
            p[0] += 1
            return ["!", nott()]
        return cmp()

    def cmp():
        l = add()
        t = peek()
        op = None
        if t["t"] == "op" and t["v"] in CMP:
            op = t["v"]
        elif t["t"] == "id" and t["v"] == "in":
            op = "in"
        if op is None:
            return l
        p[0] += 1
        r = add()
        nx = peek()
        if nx["t"] == "op" and nx["v"] in CMP:
            err('comparisons do not chain. Write "a < b && b < c", or use between(x, lo, hi)')
        return [op, l, r]

    def add():
        l = mul()
        while is_op("+") or is_op("-"):
            o = peek()["v"]
            p[0] += 1
            l = [o, l, mul()]
        return l

    def mul():
        l = unary()
        while is_op("*") or is_op("/") or is_op("%"):
            o = peek()["v"]
            p[0] += 1
            l = [o, l, unary()]
        return l

    def unary():
        if is_op("!"):
            p[0] += 1
            return ["!", unary()]
        if is_op("-"):
            p[0] += 1
            x = unary()
            return -x if (type(x) in (int, float)) else ["neg", x]
        return postfix()

    def postfix():
        x = primary()
        while True:
            if is_op("."):
                p[0] += 1
                t = peek()
                if t["t"] != "id":
                    err('expected a name after "."')
                p[0] += 1
                x = ["get", x, t["v"]]
            elif is_op("["):
                p[0] += 1
                k = ternary()
                eat("]")
                x = ["get", x, k]
            elif is_op("("):
                if not (isinstance(x, list) and x[0] == "var"):
                    err("only a named function can be called")
                p[0] += 1
                args = []
                if not is_op(")"):
                    while True:
                        args.append(ternary())
                        if is_op(","):
                            p[0] += 1
                            continue
                        break
                eat(")")
                x = [x[1]] + args
            else:
                return x

    def primary():
        t = peek()
        if t["t"] in ("num", "str"):
            p[0] += 1
            v = t["v"]
            if t["t"] == "num" and float(v).is_integer() and abs(v) < 2 ** 53:
                v = int(v)
            return v
        if t["t"] == "id":
            p[0] += 1
            w = t["v"]
            if w in ("true", "True"):
                return True
            if w in ("false", "False"):
                return False
            if w in ("null", "nil", "None", "undefined"):
                return None
            return ["var", w]
        if is_op("("):
            p[0] += 1
            x = ternary()
            eat(")")
            return x
        if is_op("["):
            p[0] += 1
            xs = ["list"]
            if not is_op("]"):
                while True:
                    xs.append(ternary())
                    if is_op(","):
                        p[0] += 1
                        continue
                    break
            eat("]")
            return xs
        if is_op("{"):
            p[0] += 1
            m = ["map"]
            if not is_op("}"):
                while True:
                    k = peek()
                    if k["t"] not in ("id", "str"):
                        err("a map key is a name or a string")
                    p[0] += 1
                    eat(":")
                    m.extend([k["v"], ternary()])
                    if is_op(","):
                        p[0] += 1
                        continue
                    break
            eat("}")
            return m
        err("the expression ends too early" if t["t"] == "end" else 'unexpected "%s"' % t["v"])

    ir = ternary()
    if peek()["t"] != "end":
        err('unexpected "%s" after the expression' % peek()["v"])
    return ir


# ---------- canonical text ----------

_PREC = {"?:": 1, "??": 1, "||": 2, "&&": 3, "==": 4, "!=": 4, "<": 4, "<=": 4, ">": 4, ">=": 4, "in": 4,
         "+": 5, "-": 5, "*": 6, "/": 6, "%": 6, "!": 7, "neg": 7}
_DUR = (("w", 604_800_000), ("d", 86_400_000), ("h", 3_600_000), ("m", 60_000), ("s", 1000))
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")


def _num_text(x) -> str:
    if type(x) is float and x.is_integer() and abs(x) < 2 ** 53:
        x = int(x)
    if type(x) is int and x >= 1000:
        for u, ms in _DUR:
            if x % ms == 0:
                return "%d%s" % (x // ms, u)
    return repr(x) if type(x) is float else str(x)


def unparse(ir, prec: int = 0) -> str:
    """IR -> the canonical spelling (durations as 3d, strings in single quotes)."""
    if ir is None:
        return "null"
    if ir is True:
        return "true"
    if ir is False:
        return "false"
    if type(ir) in (int, float):
        return _num_text(ir) if ir >= 0 else "-" + _num_text(-ir)
    if type(ir) is str:
        return "'" + ir.replace("\\", "\\\\").replace("'", "\\'") + "'"
    if not isinstance(ir, list) or not ir:
        return json.dumps(ir)
    op, a = ir[0], ir[1:]
    if op == "var":
        return str(a[0])
    if op == "get":
        base = unparse(a[0], 8)
        if type(a[1]) is str and _NAME.match(a[1]):
            return base + "." + a[1]
        return base + "[" + unparse(a[1]) + "]"
    if op == "list":
        return "[" + ", ".join(unparse(x) for x in a) + "]"
    if op == "map":
        items = []
        for i in range(0, len(a) - 1, 2):
            k = a[i]
            items.append((k if _NAME.match(str(k)) else unparse(str(k))) + ": " + unparse(a[i + 1]))
        return "{" + ", ".join(items) + "}"
    if op in ("!", "neg"):
        s = ("!" if op == "!" else "-") + unparse(a[0], 7)
    elif op == "?:":
        s = unparse(a[0], 2) + " ? " + unparse(a[1], 1) + " : " + unparse(a[2], 1)
    elif op in _PREC:
        p = _PREC[op]
        s = unparse(a[0], p if op not in ("==", "!=", "<", "<=", ">", ">=", "in") else p + 1) + " " + op + " " + unparse(a[1], p + 1)
    else:
        return op + "(" + ", ".join(unparse(x) for x in a) + ")"
    return "(" + s + ")" if _PREC.get(op, 9) < prec else s


def compile_reason(text) -> list:
    """A reason with {expressions} -> parts: strings and {"ir": IR}."""
    parts = []
    s = str(text)
    i = 0
    while i < len(s):
        o = s.find("{", i)
        if o < 0:
            parts.append(s[i:])
            break
        c = s.find("}", o)
        if c < 0:
            raise ParseError('a "{" in the reason is not closed', o)
        if o > i:
            parts.append(s[i:o])
        try:
            parts.append({"ir": parse(s[o + 1:c])})
        except ParseError as e:
            raise ParseError(str(e), o + 1 + e.pos)
        i = c + 1
    return parts
