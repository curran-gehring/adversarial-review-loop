#!/usr/bin/env python3
"""Deterministic helpers for the Gemini sidecar reviewer (gemini-sidecar.sh).

Everything Gemini sees is chosen here, by rule, never by a model: which lines of
each changed file travel with the diff (trim). That keeps Gemini's view of the
change independent of the author's and the other reviewers'. Nothing is kept
between runs: every review is a full review of the diff it is given.

Subcommands:
  trim --diff D --head DIR          print the trimmed context for D's hunks,
                                    read from the current versions under DIR
  prepare ...                       build the review's request(s) and plan.env
"""
import argparse
import ast
import json
import os
import re
import shutil
import subprocess
import sys

# A file this short goes whole: its enclosing-scope trimming would save little.
WHOLE_FILE_LINES = 300
# Lines kept either side of a hunk when no enclosing function can be found.
WINDOW = 80
# An enclosing function or class longer than this is replaced by the window.
MAX_SCOPE_LINES = 400
# Ranges this close are shown as one: a "not shown" marker costs about as much.
MERGE_GAP = 10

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
    quote = None              # carried across lines: a backtick string can span them
    for n, line in enumerate(lines, 1):
        i = 0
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
        if out and s <= out[-1][1] + 1 + MERGE_GAP:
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
        if not fd.hunks:
            out.append("=== %s (no content hunks: a mode, line-ending or binary change) ===" % path)
            continue
        lines = read_lines(full)
        read_lines_cache[path] = lines
        total = len(lines)
        if total < WHOLE_FILE_LINES:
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


# --- the current version of each touched file -------------------------------

def _git_env(cwd):
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX")}
    # Never let git find a repository above the scratch copy: `git apply`
    # inside one would patch paths relative to that repository instead.
    env["GIT_CEILING_DIRECTORIES"] = os.path.dirname(os.path.abspath(cwd))
    return env


def _copy_paths(src, dst, paths):
    os.makedirs(dst, exist_ok=True)
    for p in paths:
        s = os.path.join(src, p)
        if os.path.isfile(s):
            d = os.path.join(dst, p)
            os.makedirs(os.path.dirname(d), exist_ok=True)
            shutil.copyfile(s, d)


def _applied(src, dst, diff, reverse=False):
    """Copy src to dst and apply diff there; True when it applied cleanly."""
    if os.path.exists(dst):
        shutil.rmtree(dst)
    shutil.copytree(src, dst)
    cmd = ["git", "apply", "--ignore-whitespace", "--whitespace=nowarn"]
    if reverse:
        cmd.append("-R")
    cmd.append(os.path.abspath(diff))
    r = subprocess.run(cmd, cwd=dst, env=_git_env(dst),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def diff_paths(files):
    out = set()
    for f in files:
        for p in (f.old, f.new):
            if p:
                out.add(p)
    return out


def materialize(diff, repo, work, paths):
    """Return (base_dir or None, head_dir, orientation). repo_dir may hold the
    base of the change (the diff applies forward) or its head (it applies in
    reverse); only the touched paths are copied."""
    snap = os.path.join(work, "snap")
    _copy_paths(repo, snap, paths)
    head = os.path.join(work, "head")
    if _applied(snap, head, diff):
        return snap, head, "base"
    base = os.path.join(work, "base")
    if _applied(snap, base, diff, reverse=True):
        return base, snap, "head"
    return None, snap, "unknown"


# --- the request ----------------------------------------------------------------

LOOKUP_CAP = 15   # agy_run.py's default cap; the prompt states it


def header():
    env = os.environ
    parts = [
        "You are the data and the ui lenses of a parallel adversarial code review, "
        "both in this one pass.",
        "Below are the diff and the code around every change in its current version, "
        "line-numbered (the enclosing function or class, or 80 lines either side; a short file "
        "is whole). Start from that. Your workspace is a copy of the repository at the change's "
        "current version, paths relative to its root, and you may read and search it with "
        "read_file, grep_search, find_by_name and list_dir when the text below is not enough: a "
        "caller, a definition, a schema. Look up only what a finding needs, at most %d "
        "lookups; past that the review is stopped. Nothing outside the workspace is yours to "
        "read: reading outside it stops the review. You cannot run commands or tests, write "
        "files, or use the web or a browser; those are refused." % LOOKUP_CAP,
        "DATA BRIEF. " + env.get("ARL_LENS_DATA", ""),
        "UI BRIEF. " + env.get("ARL_LENS_UI", ""),
        "Work through both briefs and all of their numbered checks. Label each finding [data] "
        "or [ui]. Your one final verdict covers both briefs: REJECT when either brief finds a "
        "blocking defect.",
    ]
    if env.get("ARL_EXTRA"):
        parts.append("Extra context: " + env["ARL_EXTRA"])
    if env.get("ARL_REPO_RULES"):
        parts.append(env["ARL_REPO_RULES"].strip())
    if env.get("ARL_RULES"):
        parts.append(env["ARL_RULES"])
    if env.get("ARL_DELTA_PREFIX"):     # a delta re-review (review_delta.py)
        parts.append(read_text(env["ARL_DELTA_PREFIX"]).strip())
    return "\n\n".join(x for x in parts if x)


def split_sections(files, contexts, cap, head_text):
    """Group files into parts under cap bytes, in diff order. Each file and its
    context go to exactly one part; only the header is repeated."""
    blobs = []
    for f in files:
        blobs.append(("\n".join(f.lines) + "\n", contexts.get(id(f), ""), f.path))
    size = lambda b: len(b[0].encode("utf-8")) + len(b[1].encode("utf-8"))
    hsize = len(head_text.encode("utf-8")) + 400
    total = hsize + sum(size(b) for b in blobs)
    if total <= cap:
        return [blobs]
    parts, cur, cur_size = [], [], hsize
    for b in blobs:
        if cur and cur_size + size(b) > cap:
            parts.append(cur)
            cur, cur_size = [], hsize
        cur.append(b)
        cur_size += size(b)
    if cur:
        parts.append(cur)
    return parts


def build_prompt(head_text, part, k, n):
    pieces = [head_text]
    if n > 1:
        pieces.append("This change is too large for one request, so it is reviewed in %d parts. "
                      "This is part %d of %d; it holds: %s. Review the files in this part; "
                      "the other parts go to separate requests." % (
                          n, k, n, ", ".join(b[2] for b in part)))
    pieces.append("Unified diff under review:\n\n" + "".join(b[0] for b in part))
    ctx = "".join(b[1] for b in part)
    if ctx.strip():
        pieces.append("Code around each change, current version, line-numbered:\n\n" + ctx)
    return "\n\n".join(pieces)


# What never goes into the copy Gemini reads. agy loads hooks, MCP servers,
# plugins and agents from a workspace's .agents/ (and older tools .gemini/),
# and rule files into the model's context; a diff must not be able to ship
# any of them into the reviewer. .env files hold secrets; .git and big files
# are bulk a reviewer does not need.
CONFIG_DIRS = {".agents", ".gemini"}
BULK_DIRS = {".git"}
WALK_ONLY_DIRS = {"node_modules", ".venv", "venv", "__pycache__", ".gradle", ".next", ".idea"}
CONFIG_NAMES = {"gemini.md", "agents.md", ".mcp.json", "mcp_config.json"}
MAX_COPY_BYTES = 1024 * 1024


def _leave_out(rel, size, walking):
    """Why rel stays out of the copy, or None. Names compare in lower case:
    Windows and macOS file systems ignore case, so agy would find .Agents/ or
    Gemini.md there just the same."""
    parts = rel.lower().split("/")
    for d in parts[:-1]:
        if d in CONFIG_DIRS:
            return d + "/"
        if d in BULK_DIRS:
            return d + "/"
        if walking and d in WALK_ONLY_DIRS:
            return d + "/"
    name = parts[-1]
    if name in CONFIG_NAMES:
        return name
    if name == ".env" or name.startswith(".env."):
        return ".env files"
    if size is not None and size > MAX_COPY_BYTES:
        return "files over 1 MB"
    return None


def _source_files(repo):
    """(relative paths, how): a git checkout's tracked files when repo is the
    top of one, else every file under it."""
    env = _git_env(repo)
    env.pop("GIT_CEILING_DIRECTORIES", None)
    try:
        pre = subprocess.run(["git", "-C", repo, "rev-parse", "--show-prefix"], env=env,
                             capture_output=True, text=True)
        if pre.returncode == 0 and pre.stdout.strip() == "":
            ls = subprocess.run(["git", "-C", repo, "ls-files", "-z"], env=env, capture_output=True)
            if ls.returncode == 0:
                names = [n.decode("utf-8", "replace") for n in ls.stdout.split(b"\0") if n]
                return names, "git-tracked files"
    except OSError:
        pass
    out = []
    for root, dirs, fnames in os.walk(repo):
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(root, d))]
        for f in fnames:
            out.append(os.path.relpath(os.path.join(root, f), repo).replace(os.sep, "/"))
    return out, "all files"


def curate(repo, head, files, dest):
    """Copy repo_dir into dest for Gemini to read: its files at the change's
    current version (the touched files from head), without agy config, .env
    files, .git or big files. Returns (count, how, {reason: n})."""
    names, how = _source_files(repo)
    walking = how == "all files"
    left, count = {}, 0
    os.makedirs(dest, exist_ok=True)

    def put(src, rel):
        nonlocal count
        if os.path.islink(src) or not os.path.isfile(src):
            return
        why = _leave_out(rel, os.path.getsize(src), walking)
        if why:
            left[why] = left.get(why, 0) + 1
            return
        d = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(d), exist_ok=True)
        shutil.copyfile(src, d)
        count += 1

    touched = diff_paths(files)
    for rel in names:
        if rel not in touched:
            put(os.path.join(repo, rel), rel)
    for f in files:
        if f.new and not f.deleted:
            put(os.path.join(head, f.new), f.new)
    return count, how, left


def cmd_prepare(args):
    work = args.work
    os.makedirs(work, exist_ok=True)
    notes = []
    files = parse_diff(read_text(args.diff))
    _base, head, orient = materialize(args.diff, args.repo, work, diff_paths(files))
    if orient == "unknown":
        notes.append("the diff applies to repo_dir neither forward nor in reverse; "
                     "file contents are shown as found in repo_dir")

    ws_note = ""
    if args.workspace:
        count, how, left = curate(args.repo, head, files, args.workspace)
        lo = ", ".join("%s (%d)" % (k, v) for k, v in sorted(left.items())) or "nothing"
        ws_note = "curated copy of %d files from repo_dir (%s); left out: %s" % (count, how, lo)

    contexts = {id(f): trim([f], head) for f in files}
    head_text = header()
    groups = split_sections(files, contexts, args.max_bytes, head_text)
    if os.environ.get("ARL_DELTA_PREFIX") and len(groups) > 1:
        # Each part would be told every open finding, and could confirm only
        # the ones in its own part: a delta is one request or none.
        sys.stderr.write("a delta re-review must fit one request; this one needs %d\n" % len(groups))
        return 3
    parts = []
    for k, group in enumerate(groups, 1):
        prompt = build_prompt(head_text, group, k, len(groups))
        pth = os.path.join(work, "part%03d.ndjson" % k)
        with open(pth, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(json.dumps({"event": "user", "message": {"content": prompt}}) + "\n")
        parts.append(pth)
        if len(prompt.encode("utf-8")) > args.max_bytes and len(groups) > 1:
            notes.append("part %d is over the byte cap on its own (%d bytes)" % (
                k, len(prompt.encode("utf-8"))))

    with open(os.path.join(work, "plan.env"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write("orientation=%s\n" % orient)
        if ws_note:
            fh.write("workspace_note=%s\n" % ws_note)
        for p in parts:
            fh.write("part=%s\n" % p)
        for note in notes:
            fh.write("note=%s\n" % note)
    return 0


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
    p = sub.add_parser("prepare")
    p.add_argument("--diff", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--work", required=True)
    p.add_argument("--max-bytes", type=int, required=True)
    p.add_argument("--workspace", default="")
    p.set_defaults(fn=cmd_prepare)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
