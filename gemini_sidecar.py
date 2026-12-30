#!/usr/bin/env python3
"""Deterministic helpers for the Gemini sidecar reviewer (gemini-sidecar.sh).

Everything Gemini sees is chosen here, by rule, never by a model: which lines of
each changed file travel with the diff (trim), and on a re-review, what changed
since the version Gemini last reviewed (interdiff). That keeps Gemini's view of
the change independent of the author's and the other reviewers'.

Subcommands:
  trim --diff D --head DIR          print the trimmed context for D's hunks,
                                    read from the current versions under DIR
  prepare ...                       build the review's request(s) and plan.env
  parse --stream S --response R     read one agy stream-json reply
  save-state ...                    record a finished review for the next delta
  state-dir --root R --key K        print the state folder for a review key
"""
import argparse
import ast
import difflib
import hashlib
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
        self.old_mode = None
        self.new_mode = None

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
            cur.new_mode = line.split()[-1]
        elif line.startswith("deleted file mode"):
            cur.deleted = True
            cur.old_mode = line.split()[-1]
        elif line.startswith("old mode "):
            cur.old_mode = line.split()[-1]
        elif line.startswith("new mode "):
            cur.new_mode = line.split()[-1]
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


# --- the current version, the base, and the interdiff ------------------------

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


def _mode_after(files, path):
    for f in files:
        if f.new == path:
            return f.new_mode
    return None


def _mode_before(files, path):
    for f in files:
        if f.old == path:
            return f.old_mode
    return None


def interdiff(old_dir, new_dir, paths, old_files, new_files):
    """Unified diff from the earlier head to the current one, file by file.

    Compares whole file text, not stripped lines, and each version's mode, so a
    change of only the final newline, the line endings or the mode still shows
    (and still counts as a change)."""
    out = []
    for p in sorted(paths):
        a_path, b_path = os.path.join(old_dir, p), os.path.join(new_dir, p)
        a = read_text(a_path) if os.path.isfile(a_path) else None
        b = read_text(b_path) if os.path.isfile(b_path) else None
        ma, mb = _mode_after(old_files, p), _mode_after(new_files, p)
        if a == b and ma == mb:
            continue
        out.append("diff --git a/%s b/%s" % (p, p))
        if ma != mb:
            base_mode = _mode_before(new_files, p) or _mode_before(old_files, p) or "as in the base"
            out.append("old mode %s" % (ma or base_mode))
            out.append("new mode %s" % (mb or base_mode))
        if a == b:
            continue
        if a is None:
            out.append("new file mode %s" % (mb or "100644"))
        if b is None:
            out.append("deleted file mode %s" % (ma or "100644"))
        an = a.replace("\r\n", "\n") if a is not None else None
        bn = b.replace("\r\n", "\n") if b is not None else None
        if an == bn:
            out.append("line endings changed (CRLF and LF), and nothing else")
            continue
        seen = 0
        for line in difflib.unified_diff((an or "").splitlines(True), (bn or "").splitlines(True),
                                         "a/" + p if a is not None else "/dev/null",
                                         "b/" + p if b is not None else "/dev/null",
                                         n=3, lineterm=""):
            seen += 1
            if seen <= 2 or line.startswith("@@"):
                out.append(line)
            elif line.endswith("\n"):
                out.append(line[:-1])
            else:
                out.append(line)
                out.append("\\ No newline at end of file")
    return "\n".join(out) + ("\n" if out else "")


def file_sha(path):
    if not os.path.isfile(path):
        return None
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


# --- the request ----------------------------------------------------------------

def state_dir(root, key):
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", key)[:80]
    return os.path.join(root, "%s-%s" % (safe, hashlib.sha1(key.encode("utf-8")).hexdigest()[:8]))


def header(delta, prior, all_paths):
    env = os.environ
    parts = [
        "You are the data and the ui lenses of a parallel adversarial code review, "
        "both in this one pass.",
        "You have no tools in this review: you cannot run commands or tests, open files, or "
        "search, and there is no workspace. Everything you get is inlined below: the diff, and "
        "the code around every change in its current version, line-numbered (the enclosing "
        "function or class, or 80 lines either side; a short file is whole). Review that text "
        "and answer in text alone.",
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
    if delta:
        parts.append(
            "THIS IS A RE-REVIEW. You reviewed an earlier version of this change; your review of "
            "it is below. You are given ONLY what changed since that version (an interdiff from "
            "it to the current head), with the code around those changes. First confirm each "
            "finding of your earlier review, one at a time: FIXED (say what fixed it) or NOT "
            "FIXED. A finding whose code this interdiff does not touch is NOT FIXED. Any NOT "
            "FIXED blocking finding means REJECT. Then review what changed under both briefs.")
        parts.append("Files in the whole change: " + ", ".join(sorted(all_paths)))
        parts.append("YOUR EARLIER REVIEW:\n" + prior.strip())
    if env.get("ARL_RULES"):
        parts.append(env["ARL_RULES"])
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


def build_prompt(head_text, part, k, n, delta):
    pieces = [head_text]
    if n > 1:
        pieces.append("This change is too large for one request, so it is reviewed in %d parts. "
                      "This is part %d of %d; it holds: %s. Review the files in this part; "
                      "the other parts go to separate requests." % (
                          n, k, n, ", ".join(b[2] for b in part)))
    label = ("What changed since the version you last reviewed (interdiff):"
             if delta else "Unified diff under review:")
    pieces.append(label + "\n\n" + "".join(b[0] for b in part))
    ctx = "".join(b[1] for b in part)
    if ctx.strip():
        pieces.append("Code around each change, current version, line-numbered:\n\n" + ctx)
    return "\n\n".join(pieces)


def fingerprints(model):
    env = os.environ
    rules = json.dumps([env.get("ARL_LENS_DATA", ""), env.get("ARL_LENS_UI", ""),
                        env.get("ARL_RULES", ""), env.get("ARL_REPO_RULES", ""), model])
    return (hashlib.sha256(rules.encode("utf-8")).hexdigest(),
            hashlib.sha256(env.get("ARL_EXTRA", "").encode("utf-8")).hexdigest())


def load_state(sdir):
    """The saved review, or None. One file, replaced whole, so it is never a
    mixture of two reviews."""
    path = os.path.join(sdir, "state.json") if sdir else ""
    if not path or not os.path.isfile(path):
        return None
    try:
        st = json.loads(read_text(path))
    except ValueError:
        return None
    need = ("diff", "response", "status", "rules_fp", "extra_fp", "base")
    if not isinstance(st, dict) or any(k not in st for k in need) or not isinstance(st["base"], dict):
        return None
    return st


def cmd_prepare(args):
    work = args.work
    os.makedirs(work, exist_ok=True)
    notes, mode, prior_status, prior = [], "full", "", ""
    new_files = parse_diff(read_text(args.diff))
    paths = diff_paths(new_files)
    rules_fp, extra_fp = fingerprints(args.model)

    sdir = state_dir(args.state_root, args.key) if args.key and args.state_root else ""
    state = load_state(sdir)
    old_files = []
    last_diff = os.path.join(work, "last.diff")
    if state:
        with open(last_diff, "w", encoding="utf-8", newline="") as fh:
            fh.write(state["diff"])
        old_files = parse_diff(state["diff"])
        paths |= diff_paths(old_files)
    elif args.key:
        notes.append("no saved review for key %s; full review" % args.key)

    base, head, orient = materialize(args.diff, args.repo, work, paths)
    if orient == "unknown":
        notes.append("the diff applies to repo_dir neither forward nor in reverse; "
                     "file contents are shown as found in repo_dir")
    base_hashes = {p: file_sha(os.path.join(base, p)) for p in sorted(diff_paths(new_files))} \
        if base is not None else {}

    review_text, review_files = None, new_files
    if state:
        old_head = os.path.join(work, "old")
        if state["rules_fp"] != rules_fp:
            notes.append("delta re-review unavailable: the briefs, repository rules or model "
                         "changed since the last review; full review")
        elif state["extra_fp"] != extra_fp:
            # New context may bear on the parts that did not change, so neither a
            # delta nor a carried verdict covers it.
            notes.append("delta re-review unavailable: the review context changed since the "
                         "last review; full review")
        elif base is None:
            notes.append("delta re-review unavailable: the base of the change could not be "
                         "rebuilt from repo_dir; full review")
        elif any(file_sha(os.path.join(base, p)) != h for p, h in state["base"].items()):
            notes.append("delta re-review unavailable: the base of the change moved under a "
                         "file it touches; full review")
        elif not _applied(base, old_head, last_diff):
            notes.append("delta re-review unavailable: the last reviewed version does not "
                         "apply to this base; full review")
        else:
            text = interdiff(old_head, head, paths, old_files, new_files)
            if not text.strip():
                mode, prior_status = "unchanged", state["status"]
            else:
                mode, review_text, prior = "delta", text, state["response"]
                review_files = parse_diff(text)

    with open(os.path.join(work, "meta.json"), "w", encoding="utf-8", newline="\n") as fh:
        json.dump({"rules_fp": rules_fp, "extra_fp": extra_fp, "base": base_hashes}, fh)

    parts = []
    if mode != "unchanged":
        contexts = {}
        for f in review_files:
            contexts[id(f)] = trim([f], head)
        head_text = header(mode == "delta", prior, diff_paths(new_files))
        groups = split_sections(review_files, contexts, args.max_bytes, head_text)
        for k, group in enumerate(groups, 1):
            prompt = build_prompt(head_text, group, k, len(groups), mode == "delta")
            pth = os.path.join(work, "part%03d.ndjson" % k)
            with open(pth, "w", encoding="utf-8", newline="\n") as fh:
                fh.write(json.dumps({"event": "user", "message": {"content": prompt}}) + "\n")
            parts.append(pth)
            if len(prompt.encode("utf-8")) > args.max_bytes and len(groups) > 1:
                notes.append("part %d is over the byte cap on its own (%d bytes)" % (
                    k, len(prompt.encode("utf-8"))))
        if review_text is not None:
            with open(os.path.join(work, "interdiff.diff"), "w", encoding="utf-8",
                      newline="\n") as fh:
                fh.write(review_text)

    with open(os.path.join(work, "plan.env"), "w", encoding="utf-8", newline="\n") as fh:
        fh.write("mode=%s\n" % mode)
        fh.write("orientation=%s\n" % orient)
        fh.write("state_dir=%s\n" % sdir)
        fh.write("prior_status=%s\n" % prior_status.replace("\n", " "))
        for p in parts:
            fh.write("part=%s\n" % p)
        for note in notes:
            fh.write("note=%s\n" % note)
    return 0


def cmd_parse(args):
    """Print status=, error= and usage lines for one agy stream; write the
    reply to --response. The result event's status is the signal, not agy's
    exit code: agy can exit 0 on a turn that failed."""
    result, step_usage = None, []
    for line in read_text(args.stream).splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if not isinstance(ev, dict):
            continue
        if ev.get("event") == "result":
            result = ev.get("result") or {}
        su = ev.get("step_update")
        if isinstance(su, dict) and isinstance(su.get("usage"), dict):
            step_usage.append(su["usage"])
    keys = ("input_tokens", "output_tokens", "thinking_tokens", "cache_read_tokens", "total_tokens")
    usage = result.get("usage") if isinstance(result, dict) else None
    if not isinstance(usage, dict):
        usage = {k: sum(int(u.get(k) or 0) for u in step_usage) for k in keys} if step_usage else None
    out = []
    if result is None:
        out.append("status=NONE")
    else:
        out.append("status=%s" % (result.get("status") or "MISSING"))
        err = result.get("error") or result.get("error_message") or ""
        if err:
            out.append("error=%s" % str(err).replace("\n", " ")[:300])
    if usage:
        out.append("usage=" + " ".join("%s=%d" % (k, int(usage.get(k) or 0)) for k in keys))
    response = (result or {}).get("response") or ""
    with open(args.response, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(response)
    write_out("\n".join(out) + "\n")
    return 0


def cmd_save_state(args):
    meta = json.loads(read_text(args.meta))
    state = {"version": 1, "diff": read_text(args.diff), "response": read_text(args.response),
             "status": args.status, "rules_fp": meta["rules_fp"], "extra_fp": meta["extra_fp"],
             "base": meta["base"]}
    os.makedirs(args.state_dir, exist_ok=True)
    tmp = os.path.join(args.state_dir, "state.json.tmp")
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(state, fh)
    os.replace(tmp, os.path.join(args.state_dir, "state.json"))
    return 0


def cmd_state_dir(args):
    write_out(state_dir(args.root, args.key) + "\n")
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
    p.add_argument("--state-root", default="")
    p.add_argument("--key", default="")
    p.add_argument("--max-bytes", type=int, required=True)
    p.add_argument("--model", required=True)
    p.set_defaults(fn=cmd_prepare)
    p = sub.add_parser("parse")
    p.add_argument("--stream", required=True)
    p.add_argument("--response", required=True)
    p.set_defaults(fn=cmd_parse)
    p = sub.add_parser("save-state")
    p.add_argument("--state-dir", required=True)
    p.add_argument("--diff", required=True)
    p.add_argument("--response", required=True)
    p.add_argument("--status", required=True)
    p.add_argument("--meta", required=True)
    p.set_defaults(fn=cmd_save_state)
    p = sub.add_parser("state-dir")
    p.add_argument("--root", required=True)
    p.add_argument("--key", required=True)
    p.set_defaults(fn=cmd_state_dir)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
