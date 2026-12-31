#!/usr/bin/env python3
"""Delta re-reviews for every reviewer family (panel-review.sh, ARL_DELTA=1).

A re-review of a change already reviewed under the same key gives each lens
only what changed since its last review, its open findings, and the list of
files the pull request changes, in a copy of repo_dir at the previous head, so
the delta applies to it the way a full review's diff applies to the base.

  plan    decide, per lens, FULL (and why) or DELTA, and build the delta inputs
  record  after the panel: enforce "earlier findings confirmed fixed", write
          each lens's review chain into its log, and save the state

A delta is used only when it is safe: same key, same base tree, same review
rules and briefs, the same reviewer (family and model) for that lens, a
previous round that gave a verdict, a change since then that is non-empty and
at most ARL_DELTA_MAX_SHARE of the full diff, and a head the saved diff and the
new diff both rebuild cleanly from repo_dir. Anything else is a full review,
logged with the reason. The content of the previous and new heads is compared
directly, so a force-push on the same base is exact; a rebase moves the base.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gemini_sidecar import parse_diff, diff_paths, read_text, _git_env, WALK_ONLY_DIRS  # noqa: E402

DELTA_VERSION = "2"            # bump when the delta prompt changes: forces full reviews
MAX_PENDING_BYTES = 16000      # open findings above this make the next review full
MAX_FINDING_BYTES = 6000       # kept per round, from the end of the review
MAX_BASE_FILES = 200000
LOCK_WAIT_S = 60
LENSES = ("correctness", "data", "ui")
SIDECAR = "sidecar"
VERDICT_RE = re.compile(r"^\s*VERDICT\s*:\s*([A-Za-z]+)(.*)$")
# Verdicts the gate, not the reviewer, wrote: no review happened.
NO_REVIEW_RE = re.compile(
    r"panel produced no verdict|reviewer unavailable|emitted no verdict|failed to run|"
    r"did not return a successful result|could not build its request|codex reviewer unavailable", re.I)
# Every review under ARL_DELTA=1 numbers its blocking findings (ARL_DELTA_FINDING_RULE
# in lenses.sh), so each one has an id, R<round>.<n>, that a later delta must
# answer on its own line. A finding closes only on its own FIXED line.
FINDING_RE = re.compile(r"^[\s>*_`#-]*FINDING\s+(\d+)[\s*_`]*:", re.I | re.M)
PRIOR_RE = re.compile(r"^[\s>*_`-]*PRIOR\s+R(\d+)\.(\d+)[\s*_`]*:[\s*_`]*(NOT\s+FIXED|FIXED)\b", re.I | re.M)


def sha(data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return hashlib.sha256(data).hexdigest()


def write(path, text):
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)


# --- fingerprints ----------------------------------------------------------------

def _walk(repo):
    """Files under repo_dir that a review copy holds: no .git, no bulk folders."""
    for root, dirs, files in os.walk(repo):
        dirs[:] = sorted(d for d in dirs if d != ".git" and d.lower() not in WALK_ONLY_DIRS
                         and not os.path.islink(os.path.join(root, d)))
        for f in sorted(files):
            yield os.path.join(root, f)


def base_fingerprint(repo):
    """Path, size, mtime and exec bit of every file: a git archive gives every
    file its commit's time, so another base commit changes them all, and an
    edit to a checkout changes the file it touches. None when too big."""
    h = hashlib.sha256()
    n = 0
    for p in _walk(repo):
        n += 1
        if n > MAX_BASE_FILES:
            return None
        st = os.lstat(p)
        rel = os.path.relpath(p, repo).replace(os.sep, "/")
        h.update(("%s\0%d\0%d\0%d\n" % (rel, st.st_size, st.st_mtime_ns, st.st_mode & 0o111)).encode("utf-8"))
    return h.hexdigest()


def rules_fingerprint(repo):
    f = os.environ.get("ARL_RULES_FILE") or os.path.join(repo, "REVIEW-RULES.md")
    try:
        with open(f, "rb") as fh:
            return sha(fh.read())
    except OSError:
        return "none"


def briefs_fingerprint(here):
    parts = [DELTA_VERSION]
    for k in ("ARL_LENS_CORRECTNESS", "ARL_LENS_DATA", "ARL_LENS_UI", "ARL_LENS_RULES", "ARL_LENS_RULES_CLAUDE",
              "ARL_DELTA_FINDING_RULE"):
        parts.append(k + "=" + os.environ.get(k, ""))
    for f in ("gemini_sidecar.py",):   # the sidecar's prompt is written there
        try:
            parts.append(f + "=" + sha(open(os.path.join(here, f), "rb").read()))
        except OSError:
            parts.append(f + "=missing")
    return sha("\n".join(parts))


def review_key(given):
    """ARL_REVIEW_KEY, else the caller's git branch: '<origin or top>#<branch>'."""
    if given:
        return given, "ARL_REVIEW_KEY"
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    def git(*a):
        r = subprocess.run(["git"] + list(a), capture_output=True, text=True, env=env)
        return r.stdout.strip() if r.returncode == 0 else ""
    top = git("rev-parse", "--show-toplevel")
    branch = git("symbolic-ref", "--short", "-q", "HEAD")
    if not top or not branch:
        return None, None
    origin = git("-C", top, "remote", "get-url", "origin") or top
    return "%s#%s" % (origin, branch), "the caller's git branch"


# --- state -------------------------------------------------------------------------

class Lock:
    def __init__(self, d):
        self.path = os.path.join(d, "lock")

    def __enter__(self):
        t0 = time.time()
        while True:
            try:
                os.mkdir(self.path)
                return self
            except FileExistsError:
                try:
                    if time.time() - os.path.getmtime(self.path) > 3600:
                        os.rmdir(self.path)       # left by a crashed run
                        continue
                except OSError:
                    pass
                if time.time() - t0 > LOCK_WAIT_S:
                    raise TimeoutError("the review state of this key is locked: %s" % self.path)
                time.sleep(0.2)

    def __exit__(self, *exc):
        try:
            os.rmdir(self.path)
        except OSError:
            pass


def state_dir(root, key):
    return os.path.join(root, sha(key)[:20])


def load_state(d):
    """The saved state, with the last reviewed diff inside it: one file, so a
    chain and its diff are always saved, and read, together."""
    try:
        with open(os.path.join(d, "state.json"), encoding="utf-8") as fh:
            st = json.load(fh)
    except (OSError, ValueError):
        return None
    if not isinstance(st, dict) or not isinstance(st.get("diff"), str):
        return None
    st["_diff"] = st["diff"]
    return st


def save_state(d, st, diff_text):
    os.makedirs(d, exist_ok=True)
    tmp = os.path.join(d, "state.json.tmp")
    write(tmp, json.dumps(dict(st, diff=diff_text), indent=1, sort_keys=True))
    os.replace(tmp, os.path.join(d, "state.json"))


# --- heads and the interdiff ----------------------------------------------------------

def _apply(src_dir, dst_dir, diff_path):
    if os.path.exists(dst_dir):
        shutil.rmtree(dst_dir)
    shutil.copytree(src_dir, dst_dir)
    r = subprocess.run(["git", "apply", "--ignore-whitespace", "--whitespace=nowarn", os.path.abspath(diff_path)],
                       cwd=dst_dir, env=_git_env(dst_dir), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    return r.returncode == 0


def _snapshot(repo, dst, paths):
    os.makedirs(dst, exist_ok=True)
    for p in paths:
        s = os.path.join(repo, p)
        if os.path.isfile(s) and not os.path.islink(s):
            d = os.path.join(dst, p)
            os.makedirs(os.path.dirname(d), exist_ok=True)
            shutil.copy2(s, d)


def head_fingerprint(base_fp, head_dir, paths):
    h = hashlib.sha256((base_fp or "").encode())
    for p in sorted(paths):
        f = os.path.join(head_dir, p)
        if os.path.isfile(f):
            with open(f, "rb") as fh:
                c = sha(fh.read())
            h.update(("%s\0%s\0%d\n" % (p, c, os.stat(f).st_mode & 0o111)).encode("utf-8"))
        else:
            h.update(("%s\0DELETED\n" % p).encode("utf-8"))
    return h.hexdigest()


HDR_RE = re.compile(r'^(diff --git |--- |\+\+\+ )(.*)$')


def _fix_paths(line):
    """git diff --no-index names files a/prev/x and b/new/x; make them a/x, b/x."""
    m = HDR_RE.match(line)
    if not m:
        return line
    rest = m.group(2)
    for pre in ("a/prev/", "b/prev/", "a/new/", "b/new/"):
        rest = rest.replace('"' + pre, '"' + pre[:2]).replace(" " + pre, " " + pre[:2])
        if rest.startswith(pre):
            rest = pre[:2] + rest[len(pre):]
    return m.group(1) + rest


def interdiff(work):
    """Unified diff from work/prev to work/new, with clean a/ b/ paths."""
    r = subprocess.run(["git", "-c", "core.autocrlf=false", "-c", "core.quotepath=on", "diff", "--no-index",
                        "--no-color", "--no-ext-diff", "--no-renames", "prev", "new"],
                       cwd=work, env=_git_env(work), capture_output=True)
    if r.returncode not in (0, 1):
        raise RuntimeError("git diff --no-index failed: %s" % r.stderr.decode("utf-8", "replace")[:300])
    text = r.stdout.decode("utf-8", "replace")
    out = []
    for f in parse_diff(text):
        in_header = True
        for line in f.lines:
            if line.startswith("@@"):
                in_header = False
            out.append(_fix_paths(line) if in_header else line)
    return "\n".join(out) + ("\n" if out else "")


def link_tree(repo, dst):
    """repo_dir's files hard-linked into dst (copied where a link fails). Every
    reviewer runs read-only; the files the change touches are replaced, never
    written through, so repo_dir itself is never changed."""
    pairs = []
    for p in _walk(repo):
        rel = os.path.relpath(p, repo)
        d = os.path.join(dst, rel)
        os.makedirs(os.path.dirname(d), exist_ok=True)
        pairs.append((p, d))

    def put(pair):
        s, d = pair
        if os.path.islink(s):
            return
        try:
            os.link(s, d)
        except OSError:
            shutil.copy2(s, d)
    with ThreadPoolExecutor(16) as ex:
        list(ex.map(put, pairs))
    return len(pairs)


# --- findings -------------------------------------------------------------------------

def findings_text(log_text):
    """The review itself, out of a lens log: after the codex CLI's last 'codex'
    line when there is one, without its token count."""
    lines = log_text.splitlines()
    idx = [i for i, l in enumerate(lines) if l.strip() == "codex"]
    if idx:
        lines = lines[idx[-1] + 1:]
    for i, l in enumerate(lines):
        if l.strip() == "tokens used":
            lines = lines[:i]
            break
    lines = [l for l in lines if not l.startswith("REVIEW CHAIN ")]
    return "\n".join(lines).strip()


def stored_text(text):
    """What is kept of a REJECT for later rounds: all of it when short, else
    every FINDING line (so no finding loses its text) and then the end."""
    if len(text) <= MAX_FINDING_BYTES:
        return text
    heads = [l[:400] for l in text.splitlines() if FINDING_RE.match(l)]
    keep = "\n".join(heads)
    tail = text[-max(1000, MAX_FINDING_BYTES - len(keep)):]
    return "%s\n[... the review is cut here; its end follows ...]\n%s" % (keep, tail)


def last_verdict(text):
    v = None
    for line in text.splitlines():
        m = VERDICT_RE.match(line)
        if m:
            v = (m.group(1).upper(), line.strip())
    return v


def finding_ids(text):
    """The finding numbers a REJECT gave (FINDING n: lines), or [1] when it
    numbered none: the review as a whole is then one finding."""
    ids = sorted({int(m.group(1)) for m in FINDING_RE.finditer(text)})
    return ids or [1]


def answers(text):
    """({(round, n) answered FIXED}, {(round, n) answered NOT FIXED})."""
    fixed, not_fixed = set(), set()
    for m in PRIOR_RE.finditer(text):
        rid = (int(m.group(1)), int(m.group(2)))
        (not_fixed if m.group(3).upper().startswith("NOT") else fixed).add(rid)
    return fixed - not_fixed, not_fixed


def open_ids(pending):
    return ["R%d.%d" % (it["round"], n) for it in pending for n in it["ids"]]


def chain_text(chain):
    return " -> ".join("%s@%s %s" % (e["mode"], e["head"][:12], e["verdict"]) for e in chain)


# --- plan -----------------------------------------------------------------------------

def brief(lens, pending):
    who = "the Gemini data and ui reviewer" if lens == SIDECAR else "the %s lens" % lens
    where = ("The code shown and your workspace are at the current version." if lens == SIDECAR else
             "The repository you are in is that earlier version, so the diff applies to it the way a full "
             "review's diff applies to the base.")
    text = ("DELTA RE-REVIEW for %s: you already reviewed an earlier version of this pull request. "
            "The input starts with your open findings and the list of every file the pull request changes, "
            "then a diff of ONLY what changed since that review. %s "
            "Your verdict covers the WHOLE pull request, not only these changes: check the new changes, "
            "and check that they do not break anything else the pull request changes or calls. You may "
            "open any file the pull request changes; the whole pull-request diff against its base is "
            ".arl-review/pr.diff." % (who, where))
    if pending:
        text += (" Your open findings are listed with ids (%s). Answer each one on its own line, "
                 "`PRIOR R<k>.<n>: FIXED` or `PRIOR R<k>.<n>: NOT FIXED -- <why>`. A finding closes only on its "
                 "own FIXED line; an APPROVE that leaves any open counts as a REJECT." % ", ".join(open_ids(pending)))
    return text


def prefix(lens, entry, pr_paths):
    who = "the Gemini data and ui reviewer" if lens == SIDECAR else "the %s lens" % lens
    out = ["=== DELTA RE-REVIEW for %s ===" % who,
           "Review chain so far: %s" % chain_text(entry["chain"]),
           "",
           "Every file this pull request changes against its base (you may open any of them; the whole "
           "pull-request diff is .arl-review/pr.diff):"]
    out += ["- %s" % p for p in sorted(pr_paths)]
    out.append("")
    pending = entry.get("pending") or []
    if pending:
        out.append("Your findings from earlier rounds that are still open: %s. Check each one against the "
                   "code as it is now and answer it by its id (FINDING n of round k is R<k>.<n>):"
                   % ", ".join(open_ids(pending)))
        for item in pending:
            out.append("--- round %d (%s review, %s); still open: %s ---" % (
                item["round"], item["mode"], item["verdict"],
                ", ".join("R%d.%d" % (item["round"], n) for n in item["ids"])))
            out.append(item["text"])
        out.append("")
    else:
        out.append("You approved the previous version: you have no open findings.")
        out.append("")
    out.append("=== The unified diff below is ONLY what changed since your last review ===")
    return "\n".join(out) + "\n"


def cmd_plan(args):
    here = os.path.dirname(os.path.abspath(__file__))
    work = args.work
    os.makedirs(work, exist_ok=True)
    reviewers = dict(kv.split("=", 1) for kv in args.reviewers.split(",") if kv)
    full_text = read_text(args.diff)
    files = parse_diff(full_text)
    new_paths = diff_paths(files)
    plan = {"lenses": {}, "key": None, "dir": None, "gen": None}
    lines = []

    def all_full(why):
        for lens in reviewers:
            plan["lenses"][lens] = {"mode": "FULL", "reason": why, "reviewer": reviewers[lens]}

    key, how = review_key(args.key)
    base_fp = base_fingerprint(args.repo)
    rules_fp = rules_fingerprint(args.repo)
    briefs_fp = briefs_fingerprint(here)
    plan.update(base_fp=base_fp, rules_fp=rules_fp, briefs_fp=briefs_fp)

    # The new head, built from repo_dir as the base: needed for every chain.
    snap = os.path.join(work, "i", "snap")
    st = None
    if key:
        plan["key"] = key
        plan["dir"] = state_dir(args.state, key)
        lines.append("key %s (from %s)" % (key, how))
        with Lock(plan["dir"]) if os.path.isdir(plan["dir"]) else _NoLock():
            st = load_state(plan["dir"])
        plan["gen"] = st.get("gen") if st else None
    old_paths = diff_paths(parse_diff(st["_diff"])) if st else set()
    _snapshot(args.repo, snap, new_paths | old_paths)
    new_ok = _apply(snap, os.path.join(work, "i", "new"), args.diff)
    plan["head_fp"] = head_fingerprint(base_fp, os.path.join(work, "i", "new"), new_paths) if new_ok and base_fp else None

    if not key:
        all_full("no review key: set ARL_REVIEW_KEY, or run from the change's git branch")
    elif args.force_full:
        all_full("ARL_REVIEW_FULL=1")
    elif st is None:
        all_full("first review of this change")
    elif base_fp is None:
        all_full("repo_dir holds too many files to fingerprint")
    elif plan["head_fp"] is None:
        all_full("the diff does not apply to repo_dir as its base")
    elif st.get("base_fp") != base_fp:
        all_full("the base changed (repo_dir is not the base of the last review)")
    elif st.get("rules_fp") != rules_fp:
        all_full("the repository review rules changed")
    elif st.get("briefs_fp") != briefs_fp:
        all_full("the review briefs changed")
    else:
        prev_diff = os.path.join(work, "i", "prev.diff")
        write(prev_diff, st["_diff"])
        if not _apply(snap, os.path.join(work, "i", "prev"), prev_diff):
            all_full("the last reviewed diff no longer rebuilds from repo_dir")
        elif head_fingerprint(base_fp, os.path.join(work, "i", "prev"), old_paths) != st.get("head_fp"):
            all_full("the saved review state does not match its own diff")
        else:
            idiff = interdiff(os.path.join(work, "i"))
            share = len(idiff.encode()) / max(1, len(full_text.encode()))
            max_share = float(os.environ.get("ARL_DELTA_MAX_SHARE", "0.5"))
            if not idiff.strip():
                all_full("nothing changed since the last review")
            elif share > max_share:
                all_full("the change since the last review is %d%% of the full diff (over ARL_DELTA_MAX_SHARE=%s)"
                         % (round(share * 100), max_share))
            else:
                write(os.path.join(work, "interdiff.diff"), idiff)
                plan["share"] = share
                for lens, rv in reviewers.items():
                    e = (st.get("lenses") or {}).get(lens)
                    why = None
                    # OpenRouter and the gemini panel backend see only what the
                    # prompt holds, so a delta would hide the rest of the PR.
                    if lens != SIDECAR and rv.split(":", 1)[0] in ("openrouter", "gemini"):
                        why = "this reviewer cannot open files, so it reviews in full"
                    elif not e or not e.get("chain"):
                        b = e.get("broken") if e else None
                        why = "no earlier review of this lens" if not b else \
                              "the last review of this lens gave no verdict" if b in (True, "no verdict") else \
                              "the last review of this lens cannot be continued (%s)" % b
                    elif e.get("reviewer") != rv:
                        why = "the reviewer changed (%s, was %s)" % (rv, e.get("reviewer"))
                    elif e["chain"][-1]["head"] != st.get("head_fp"):
                        why = "this lens's chain does not reach the last reviewed head"
                    elif sum(len(p["text"]) for p in e.get("pending") or []) > MAX_PENDING_BYTES:
                        why = "too many open findings for a delta"
                    if why:
                        plan["lenses"][lens] = {"mode": "FULL", "reason": why, "reviewer": rv}
                    else:
                        plan["lenses"][lens] = {"mode": "DELTA", "reviewer": rv, "chain": e["chain"],
                                                "pending": e.get("pending") or []}
                        write(os.path.join(work, lens + ".prefix"), prefix(lens, e, new_paths))
                        write(os.path.join(work, lens + ".brief"), brief(lens, e.get("pending")))
                if any(v["mode"] == "DELTA" for v in plan["lenses"].values()):
                    ws = os.path.join(work, "prevhead")
                    n = link_tree(args.repo, ws)
                    prev = os.path.join(work, "i", "prev")
                    for p in old_paths | new_paths:
                        d = os.path.join(ws, p)
                        if os.path.lexists(d):
                            os.remove(d)          # unlink; never write through a link
                        s = os.path.join(prev, p)
                        if os.path.isfile(s):
                            os.makedirs(os.path.dirname(d), exist_ok=True)
                            shutil.copy2(s, d)
                    os.makedirs(os.path.join(ws, ".arl-review"), exist_ok=True)
                    shutil.copyfile(args.diff, os.path.join(ws, ".arl-review", "pr.diff"))
                    write(os.path.join(work, "no-rules.md"), "")
                    lines.append("delta of %d bytes (%d%% of the full diff); copy of repo_dir at the previous head: "
                                 "%d files" % (len(idiff.encode()), round(share * 100), n))
    for lens in reviewers:
        v = plan["lenses"][lens]
        if v["mode"] == "DELTA":
            lines.append("%s: DELTA -- chain %s, %d open finding round(s)"
                         % (lens, chain_text(v["chain"]), len(v["pending"])))
        else:
            lines.append("%s: FULL -- %s" % (lens, v["reason"]))
        write(os.path.join(work, lens + ".mode"), v["mode"] + "\n")
    write(os.path.join(work, "plan.json"), json.dumps(plan, indent=1))
    sys.stdout.write("".join("delta review: %s\n" % l for l in lines))
    return 0


class _NoLock:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


# --- record ---------------------------------------------------------------------------

def _lens_outcome(lens, out):
    """(verdict or None, review text, log path, why its chain cannot go on or
    None) for one lens of the panel."""
    if lens == SIDECAR:
        log = out + ".gemini-sidecar.log"
        try:
            text = read_text(log)
        except OSError:
            return None, "", log, None
        st = [l for l in text.splitlines() if l.startswith("GEMINI_SIDECAR: ")]
        last = st[-1][len("GEMINI_SIDECAR: "):] if st else ""
        dec = last.split(" ", 1)[0]
        body = "\n".join(l[2:] if l.startswith("| ") else l for l in text.splitlines()
                         if not l.startswith(("GEMINI_", "gemini sidecar:", "workspace:", "note:")))
        if dec not in ("APPROVE", "REJECT"):
            return None, "", log, None
        parts = [int(m.group(1)) for m in re.finditer(r"^=== part \d+/(\d+) ===$", text, re.M)]
        if parts and max(parts) > 1:
            # Each request numbered its findings from 1, so their ids collide.
            return dec, findings_text(body), log, "its review was split into %d requests, each " \
                "numbering its findings from 1" % max(parts)
        return dec, findings_text(body), log, None
    log = "%s.%s.log" % (out, lens)
    for fb in (".codex.log", ".gemini.log", ".gemini-fallback.log"):
        if os.path.exists("%s.%s%s" % (out, lens, fb)):
            return None, "", log, None       # the verdict came from a fallback reviewer
    try:
        text = read_text(log)
    except OSError:
        return None, "", log, None
    v = last_verdict(text)
    if not v or v[0] not in ("APPROVE", "REJECT") or NO_REVIEW_RE.search(v[1]):
        return None, "", log, None
    return v[0], findings_text(text), log, None


def _append(log, text):
    """Add text on a line of its own: a reply that ends without a newline
    must not have its VERDICT line run into what follows."""
    sep = ""
    try:
        with open(log, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            if fh.tell():
                fh.seek(-1, os.SEEK_END)
                sep = "" if fh.read(1) == b"\n" else "\n"
    except OSError:
        pass
    with open(log, "a", encoding="utf-8", newline="\n") as fh:
        fh.write(sep + text)


def cmd_record(args):
    with open(os.path.join(args.work, "plan.json"), encoding="utf-8") as fh:
        plan = json.load(fh)
    if not plan.get("key"):
        return 0
    d = plan["dir"]
    os.makedirs(d, exist_ok=True)
    diff_text = read_text(args.diff)
    with Lock(d):
        st = load_state(d)
        if (st.get("gen") if st else None) != plan.get("gen"):
            # Another review of this key saved its state meanwhile: this run's
            # chain can no longer be checked, so it records nothing.
            for lens, p in plan["lenses"].items():
                verdict, _text, log, _ = _lens_outcome(lens, args.out)
                if p["mode"] == "DELTA" and verdict == "APPROVE":
                    _force_reject(lens, log, "another review of this key ran meanwhile, so the chain behind this "
                                             "delta cannot be checked; run it again")
                elif lens != SIDECAR:
                    _append(log, "REVIEW CHAIN (%s, %s): not recorded -- another review of this key ran meanwhile\n"
                            % (lens, p["reviewer"]))
            return 0
        lenses = dict((st or {}).get("lenses") or {})
        rnd = ((st or {}).get("round") or 0) + 1
        for lens, p in plan["lenses"].items():
            verdict, text, log, no_chain = _lens_outcome(lens, args.out)
            mode = p["mode"]
            pending = p.get("pending") or []
            own = [{"round": rnd, "mode": mode.lower(), "verdict": verdict, "text": stored_text(text),
                    "ids": finding_ids(text)}] if verdict == "REJECT" else []
            if mode == "DELTA" and verdict and pending:
                fixed, _not_fixed = answers(text)
                remaining = []
                for it in pending:
                    left = [n for n in it["ids"] if (it["round"], n) not in fixed]
                    if left:
                        remaining.append(dict(it, ids=left))
                if remaining and verdict == "APPROVE":
                    _force_reject(lens, log, "delta re-review: earlier findings not confirmed fixed: %s (each needs "
                                             "its own PRIOR R<k>.<n>: FIXED line)" % ", ".join(open_ids(remaining)))
                    verdict = "REJECT"
                new_pending = remaining + own
            else:
                new_pending = own
            if verdict is None or not plan.get("head_fp") or no_chain:
                why = "no verdict from this lens's own reviewer" if verdict is None else \
                    no_chain or "the diff does not apply to repo_dir as its base"
                lenses[lens] = {"reviewer": p["reviewer"], "chain": [], "pending": [],
                                "broken": "no verdict" if verdict is None else why}
                _append(log, "%sREVIEW CHAIN (%s, %s): none -- %s; the next review of this lens is full\n"
                        % ("GEMINI_" if lens == SIDECAR else "", lens, p["reviewer"], why))
                continue
            entry = {"mode": mode.lower(), "head": plan["head_fp"], "verdict": verdict}
            chain = (p.get("chain") or []) + [entry] if mode == "DELTA" else [entry]
            lenses[lens] = {"reviewer": p["reviewer"], "chain": chain, "pending": new_pending}
            line = "REVIEW CHAIN (%s, %s): %s; base %s\n" % (lens, p["reviewer"], chain_text(chain),
                                                           plan["base_fp"][:12])
            if lens == SIDECAR:
                _append(log, "GEMINI_" + line)
            else:
                _append(log, line)
        new = {"key": plan["key"], "gen": ((st or {}).get("gen") or 0) + 1, "round": rnd,
               "base_fp": plan["base_fp"], "rules_fp": plan["rules_fp"], "briefs_fp": plan["briefs_fp"],
               "head_fp": plan.get("head_fp"), "lenses": lenses, "saved": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
        save_state(d, new, diff_text)
    return 0


def cmd_demote(args):
    """Record that a lens planned as a delta reviewed in full instead."""
    path = os.path.join(args.work, "plan.json")
    with open(path, encoding="utf-8") as fh:
        plan = json.load(fh)
    p = plan["lenses"][args.lens]
    plan["lenses"][args.lens] = {"mode": "FULL", "reason": args.reason, "reviewer": p["reviewer"]}
    write(path, json.dumps(plan, indent=1))
    write(os.path.join(args.work, args.lens + ".mode"), "FULL\n")
    return 0


def _force_reject(lens, log, why):
    if lens == SIDECAR:
        _append(log, "GEMINI_SIDECAR: REJECT -- %s\n" % why)
    else:
        _append(log, "VERDICT: REJECT -- %s\n" % why)


def main(argv):
    ap = argparse.ArgumentParser(prog="review_delta.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--key", default="")
    p.add_argument("--state", required=True)
    p.add_argument("--diff", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--work", required=True)
    p.add_argument("--reviewers", required=True, help="lens=backend:model,...")
    p.add_argument("--force-full", action="store_true")
    r = sub.add_parser("record")
    r.add_argument("--work", required=True)
    r.add_argument("--diff", required=True)
    r.add_argument("--out", required=True)
    m = sub.add_parser("demote")
    m.add_argument("--work", required=True)
    m.add_argument("--lens", required=True)
    m.add_argument("--reason", required=True)
    a = ap.parse_args(argv)
    return {"plan": cmd_plan, "record": cmd_record, "demote": cmd_demote}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
