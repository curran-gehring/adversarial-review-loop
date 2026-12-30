#!/usr/bin/env python3
"""Deterministic helpers for the Gemini sidecar reviewer (gemini-sidecar.sh).

Everything Gemini sees is chosen here, by rule, never by a model: which lines of
each changed file travel with the diff (trim), and on a re-review, what changed
since the version Gemini last reviewed (interdiff). That keeps Gemini's view of
the change independent of the author's and the other reviewers'.

Subcommands:
  trim --diff D --head DIR          print the trimmed context for D's hunks,
                                    read from the current versions under DIR
"""
import argparse
import ast
import os
import re
import sys

# A file this short goes whole: its enclosing-scope trimming would save little.
WHOLE_FILE_LINES = 300
# Lines kept either side of a hunk when no enclosing function can be found.
WINDOW = 80
# An enclosing function or class longer than this is replaced by the window.
MAX_SCOPE_LINES = 400

HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
JS_EXTS = {".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts", ".vue",
           ".svelte", ".java", ".kt", ".kts", ".swift", ".cs", ".go", ".rs",
           ".c", ".h", ".cc", ".cpp", ".hpp", ".m", ".mm", ".scala", ".dart", ".php"}
CONTROL_RE = re.compile(r"^\s*(\}\s*)?(if|for|while|switch|catch|else|do|try|finally|with|return)\b")
FUNC_RE = re.compile(r"\bfunction\b|=>|\bclass\b|\binterface\b|\bfunc\b|\bfun\b|\bfn\b|\bdef\b")
METHOD_RE = re.compile(r"[\w$>\]]\s*\([^;]*\)\s*(:[^{;]*|->[^{;]*|throws[^{;]*)?\{\s*$")


# --- diff parsing -------------------------------------------------------------

def _unquote(p):
    """Decode a git C-quoted path ("caf\\303\\251.py"), else return it as is."""
    if len(p) >= 2 and p[0] == '"' and p[-1] == '"':
        raw = p[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape")
        return raw.encode("latin-1", "replace").decode("utf-8", "replace")
    return p


def _strip_prefix(p):
    p = _unquote(p.split("\t", 1)[0].rstrip("\r"))
    if p == "/dev/null":
        return None
    if p[:2] in ("a/", "b/"):
        return p[2:]
    return p


class FileDiff:
    def __init__(self):
        self.old = None      # path before, None when added
        self.new = None      # path after, None when deleted
        self.lines = []      # this file's lines of the diff, headers included
        self.hunks = []      # (new_start, new_len) per hunk
        self.added = False
        self.deleted = False
        self.saw_old_header = False

    @property
    def path(self):
        return self.new or self.old


def parse_diff(text):
    """Split a unified diff into per-file sections, counting hunk lines exactly
    so a removed line that reads '--- a/x' is never taken for a header."""
    files, cur = [], None
    old_left = new_left = 0
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        if old_left > 0 or new_left > 0:
            if line.startswith("\\"):
                pass
            elif line.startswith("-"):
                old_left -= 1
            elif line.startswith("+"):
                new_left -= 1
            else:
                old_left -= 1
                new_left -= 1
            cur.lines.append(line)
            i += 1
            continue
        if line.startswith("\\") and cur is not None:
            cur.lines.append(line)
            i += 1
            continue
        # A "---" header opens a new file only in a diff without "diff --git"
        # lines, or after the current file's own "---" or hunks.
        starts_file = line.startswith("diff --git ") or (
            line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ ")
            and (cur is None or cur.hunks or cur.saw_old_header))
        if starts_file:
            cur = FileDiff()
            files.append(cur)
            if line.startswith("diff --git "):
                m = re.match(r'^diff --git ("(?:[^"\\]|\\.)*"|\S+) ("(?:[^"\\]|\\.)*"|\S+)$', line)
                if m:
                    cur.old, cur.new = _strip_prefix(m.group(1)), _strip_prefix(m.group(2))
            cur.lines.append(line)
            i += 1
            continue
        if cur is None:
            i += 1
            continue
        cur.lines.append(line)
        if line.startswith("--- "):
            cur.saw_old_header = True
            cur.old = _strip_prefix(line[4:])
            cur.added = cur.old is None
        elif line.startswith("+++ "):
            cur.new = _strip_prefix(line[4:])
            cur.deleted = cur.new is None
        elif line.startswith("new file mode"):
            cur.added = True
        elif line.startswith("deleted file mode"):
            cur.deleted = True
        elif line.startswith("rename from "):
            cur.old = _unquote(line[len("rename from "):])
        elif line.startswith("rename to "):
            cur.new = _unquote(line[len("rename to "):])
        else:
            m = HUNK_RE.match(line)
            if m:
                old_left = int(m.group(2)) if m.group(2) is not None else 1
                new_left = int(m.group(4)) if m.group(4) is not None else 1
                cur.hunks.append((int(m.group(3)), new_left))
        i += 1
    for f in files:
        if f.added:
            f.old = None
        if f.deleted:
            f.new = None
    return files


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace", newline="") as fh:
        return [l.rstrip("\r\n") for l in fh.read().splitlines()]


# --- scopes -------------------------------------------------------------------

def python_scopes(lines):
    """(start, end) of every function and class, decorators included; None when
    the file does not parse."""
    try:
        tree = ast.parse("\n".join(lines) + "\n")
    except (SyntaxError, ValueError):
        return None
    out = []
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            start = min([node.lineno] + [d.lineno for d in node.decorator_list])
            out.append((start, node.end_lineno))
    return out


def brace_scopes(lines):
    """(start, end) of every brace block whose opening reads like a function,
    method or class. Braces inside strings and comments are skipped."""
    stack, out = [], []
    in_block_comment = False
    for n, line in enumerate(lines, 1):
        i, quote = 0, None
        while i < len(line):
            c = line[i]
            two = line[i:i + 2]
            if in_block_comment:
                if two == "*/":
                    in_block_comment = False
                    i += 2
                    continue
                i += 1
                continue
            if quote:
                if c == "\\":
                    i += 2
                    continue
                if c == quote:
                    quote = None
                i += 1
                continue
            if two == "//":
                break
            if two == "/*":
                in_block_comment = True
                i += 2
                continue
            if c in "\"'`":
                quote = c
            elif c == "{":
                stack.append(n)
            elif c == "}" and stack:
                start = stack.pop()
                if _reads_like_scope(lines, start):
                    out.append((start, n))
            i += 1
        # A backtick string may span lines; others end with the line.
        if quote and quote != "`":
            quote = None
    return out


def _reads_like_scope(lines, n):
    header = lines[n - 1]
    if CONTROL_RE.match(header):
        return False
    if FUNC_RE.search(header) or METHOD_RE.search(header):
        return True
    # A signature broken over lines: "foo(\n  a,\n) {"
    if header.strip().startswith(")") and n >= 2:
        for k in range(n - 2, max(-1, n - 8), -1):
            if "(" in lines[k]:
                return not CONTROL_RE.match(lines[k])
    return False


def enclosing(scopes, line):
    inner = None
    for s, e in scopes:
        if s <= line <= e and (inner is None or (e - s) < (inner[1] - inner[0])):
            inner = (s, e)
    return inner


def hunk_ranges(fd, total, path):
    """Line ranges of the current file to show for this file's hunks."""
    ext = os.path.splitext(path)[1].lower()
    scopes = None
    if ext == ".py":
        scopes = python_scopes(read_lines_cache[path])
    elif ext in JS_EXTS:
        scopes = brace_scopes(read_lines_cache[path])

    def expand(line):
        if scopes:
            sc = enclosing(scopes, line)
            if sc and sc[1] - sc[0] + 1 <= MAX_SCOPE_LINES:
                return sc
        return (max(1, line - WINDOW), min(total, line + WINDOW))

    ranges = []
    for start, length in fd.hunks:
        first = max(1, start)
        last = max(first, start + length - 1)
        a, b = expand(first), expand(last)
        ranges.append((max(1, min(a[0], first)), min(total, max(b[1], last))))
    return merge(ranges)


def merge(ranges):
    out = []
    for s, e in sorted(ranges):
        if out and s <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], e))
        else:
            out.append((s, e))
    return out


read_lines_cache = {}


def trim(files, head):
    """The trimmed context for every file in the diff, as text."""
    out = []
    for fd in files:
        path = fd.path
        if fd.deleted or not path:
            continue
        if fd.added:
            out.append("=== %s (new file; its whole content is in the diff) ===" % path)
            continue
        full = os.path.join(head, path)
        if not os.path.isfile(full):
            out.append("=== %s (current version not available) ===" % path)
            continue
        lines = read_lines(full)
        read_lines_cache[path] = lines
        total = len(lines)
        if total < WHOLE_FILE_LINES or not fd.hunks:
            out.append("=== %s (current version, %d lines; whole file) ===" % (path, total))
            ranges = [(1, total)] if total else []
        else:
            ranges = hunk_ranges(fd, total, path)
            out.append("=== %s (current version, %d lines; showing lines %s) ===" % (
                path, total, ", ".join("%d-%d" % r for r in ranges)))
        prev = 0
        for s, e in ranges:
            if s > prev + 1:
                out.append("   ... lines %d-%d not shown ..." % (prev + 1, s - 1))
            for n in range(s, e + 1):
                out.append("%6d | %s" % (n, lines[n - 1]))
            prev = e
        if ranges and prev < total:
            out.append("   ... lines %d-%d not shown ..." % (prev + 1, total))
        out.append("")
    return "\n".join(out) + ("\n" if out else "")


def read_text(path):
    with open(path, encoding="utf-8", errors="replace", newline="") as fh:
        return fh.read()


# --- commands -----------------------------------------------------------------

def write_out(text):
    """UTF-8 with LF line ends whatever the console, so Windows output matches."""
    sys.stdout.buffer.write(text.encode("utf-8"))
    sys.stdout.flush()


def cmd_trim(args):
    write_out(trim(parse_diff(read_text(args.diff)), args.head))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(prog="gemini_sidecar.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("trim")
    p.add_argument("--diff", required=True)
    p.add_argument("--head", required=True)
    p.set_defaults(fn=cmd_trim)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
