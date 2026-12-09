#!/usr/bin/env python3
"""Minimal, dependency-free TOML reader for Simbr.

Usage: cfg.py [--lines] <file> <dotted.key>
Prints the value (lists are space-joined, or one item per line with --lines).
Exits with code 3 if the key is missing.

Supports the TOML subset Simbr configs use: [section] / [a.b] headers,
key = "string" | 'string' | int | true/false, and single- or multi-line
string arrays ["a", "b"]. Uses stdlib tomllib on Python 3.11+ and falls back
to the micro-parser on older Python 3 releases.
"""
import sys


def _strip_comment(line):
    """Strip an unquoted '#' comment from a TOML line."""
    q = None
    esc = False
    for i, ch in enumerate(line):
        if esc:
            esc = False
            continue
        if q == '"' and ch == "\\":
            esc = True
            continue
        if q:
            if ch == q:
                q = None
            continue
        if ch in "\"'":
            q = ch
        elif ch == "#":
            return line[:i]
    return line


def _unquote_key(k):
    k = k.strip()
    if len(k) >= 2 and k[0] == '"' and k[-1] == '"':
        return _unescape_double(k[1:-1])
    if len(k) >= 2 and k[0] == "'" and k[-1] == "'":
        return k[1:-1]
    return k


def _split_table_path(s):
    out, buf, q, esc = [], [], None, False
    for ch in s:
        if q:
            buf.append(ch)
            if esc:
                esc = False
            elif q == '"' and ch == "\\":
                esc = True
            elif ch == q:
                q = None
            continue
        if ch in "\"'":
            q = ch
            buf.append(ch)
        elif ch == ".":
            out.append(_unquote_key("".join(buf)))
            buf = []
        else:
            buf.append(ch)
    if buf:
        out.append(_unquote_key("".join(buf)))
    return out


def _parse(text):
    data_root = {}
    cur = data_root
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = _strip_comment(lines[i]).strip()
        i += 1
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            cur = data_root
            for part in _split_table_path(line[1:-1].strip()):
                cur = cur.setdefault(part, {})
            continue
        if "=" not in line:
            continue
        key, _, val = line.partition("=")
        val = val.strip()
        # Accumulate multi-line arrays "[ ... \n ... ]"
        if val.startswith("[") and not val.endswith("]"):
            parts = [val]
            while i < len(lines):
                nxt = _strip_comment(lines[i]).strip()
                i += 1
                if nxt:
                    parts.append(nxt)
                    if nxt.endswith("]"):
                        break
            val = " ".join(parts)
        cur[_unquote_key(key)] = _value(val)
    return data_root


def _unescape_double(s):
    out = []
    i = 0
    n = len(s)
    esc_map = {'"': '"', "\\": "\\", "n": "\n", "r": "\r", "t": "\t"}
    while i < n:
        ch = s[i]
        if ch == "\\" and i + 1 < n and s[i + 1] in esc_map:
            out.append(esc_map[s[i + 1]])
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _value(v):
    if v.startswith("[") and v.endswith("]"):
        inner = v[1:-1].strip()
        if not inner:
            return []
        return [_value(x.strip()) for x in _split_top(inner) if x.strip()]
    if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
        return _unescape_double(v[1:-1])
    if len(v) >= 2 and v[0] == "'" and v[-1] == "'":
        return v[1:-1]
    if v in ("true", "false"):
        return v == "true"
    try:
        return int(v)
    except ValueError:
        return v


def _split_top(s):
    out, depth, buf, q, esc = [], 0, [], None, False
    for ch in s:
        if q:
            buf.append(ch)
            if esc:
                esc = False
            elif q == '"' and ch == "\\":
                esc = True
            elif ch == q:
                q = None
            continue
        if ch in "\"'":
            q = ch
            buf.append(ch)
        elif ch == "[":
            depth += 1
            buf.append(ch)
        elif ch == "]":
            depth -= 1
            buf.append(ch)
        elif ch == "," and depth == 0:
            out.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
    if buf:
        out.append("".join(buf))
    return out


def load(path):
    try:
        import tomllib
        with open(path, "rb") as fh:
            return tomllib.load(fh)
    except ModuleNotFoundError:
        with open(path, encoding="utf-8") as fh:
            return _parse(fh.read())


def main():
    argv = sys.argv[1:]
    lines_mode = False
    if argv and argv[0] == "--lines":
        lines_mode = True
        argv = argv[1:]
    if len(argv) != 2:
        sys.exit("usage: cfg.py [--lines] <file> <dotted.key>")
    cur = load(argv[0])
    for k in argv[1].split("."):
        if not isinstance(cur, dict) or k not in cur:
            sys.exit(3)
        cur = cur[k]
    if isinstance(cur, list):
        sep = "\n" if lines_mode else " "
        print(sep.join(str(x) for x in cur))
    elif isinstance(cur, bool):
        print("true" if cur else "false")
    else:
        print(cur)


if __name__ == "__main__":
    main()
