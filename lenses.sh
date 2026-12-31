#!/usr/bin/env bash
# Shared lens definitions for every fan-out backend (codex / claude / openrouter).
#
# Sourced, never executed. Keeping one copy means a wording change lands in all
# backends at once — three drifting copies of a safety gate's prompts is a way
# for the gate to quietly stop asking the same question of each reviewer.
#
# Exposes: ARL_LENS_CORRECTNESS, ARL_LENS_DATA, ARL_LENS_UI, ARL_LENS_RULES,
#          ARL_LENS_RULES_CLAUDE, ARL_GEMINI_SIDECAR_PATHS_DEFAULT,
#          ARL_GEMINI_SIDECAR_OWNERS, arl_gemini_sidecar_decision

ARL_LENS_CORRECTNESS="Review ONLY correctness & concurrency: logic/ordering bugs, off-by-one and boundary errors, race conditions, threading/async and isolation, object lifecycle, null/undefined/force-unwrap and crash paths, resource leaks and reference cycles, error handling. Then work through every numbered check below, one at a time; each is a class of defect that reviewers have approved here before, so do not stop at the first finding or approve before the last check. REJECT for a defect this change introduces that ordinary use will reach, and say how. Code that cannot do what it was added for counts too, such as a style, prop or handler the framework ignores. These stay non-blocking notes: malformed input that no caller sends, a volume far above normal, a difference too small for anyone to act on, another person's edit not yet shown by a view that does not poll, a test that could be stronger, and a weakness that was there before the change. (1) Late completion (the most common miss): for every request, callback, timer, poll and event handler the change adds or touches, ask what happens when it finishes after something newer began: another request or save, a switch to another record, ticket, user, session or scope, a route change, unmount, or the access that allowed it ending. A late result must not overwrite newer state, act on the wrong record, or move the user. (2) Check then act: a check and the write it guards run under the same lock, transaction or snapshot, and a check made before waiting on a lock, a query or the network is made again after it. Consider two tabs, two handlers for one gesture, two workers or a second launch doing the same thing at once, and a reader that can open a file while it is half written. (3) Release on every way out: a microphone, camera, timer, subprocess, lock, claim, connection or object URL that the change acquires is released on success, error, cancel and unmount, and when the condition that allowed it ends, such as a confirmation withdrawn or a token expiring. (4) Switching the subject: state that belongs to one record, ticket, user or scope (a retry block, a draft, a pending upload, a selection, an open detail) is reset or keyed when the view moves to another, so the next one starts clean. (5) Every way in, for a live view (a feed, a status, a poll): it shows the current state when it mounts with data already present, becomes visible again, resumes or reconnects, and does not wait for the next change to catch up. (6) Counts and limits: a cap still holds after the item being added (at most N, not N+1); a comparison at a boundary or watermark takes the intended side when the values are equal; a rule added for one path holds on every path that needs it (each branch, a remainder, a retry, the other caller). (7) Ordinary edge values: empty, one item, all values equal, zero as a real value and not as missing, a denominator or fit that a narrow filter makes zero, and the first run on a fresh install. (8) One value in two forms: an unchanged or duplicate check compares like with like (decimal with float, text with number, ordered with unordered), and a cache that single writes can fill is not treated as complete because it is not empty. (9) Kinds of failure: a refusal given for a passing reason (a duplicate session still retiring, a lock still held, a server restarting) is retried, and only a permanent one stops the work for good. (10) Checks that check the change: a test, audit or verification step reads the file, fixture or build that this change actually ships."
ARL_LENS_DATA="Review ONLY data & persistence: SQL and schema, migrations, sync/record round-trips, serialization/parsing, units and coordinate math, and set/index/dedupe logic. Then work through every numbered check below, one at a time; each is a class of defect that reviewers have approved here before, so do not stop at the first finding or approve before the last check. REJECT for a defect this change introduces that ordinary use will reach, and say how. Code that cannot do what it was added for counts too, such as a style, prop or handler the framework ignores. These stay non-blocking notes: malformed input that no caller sends, a volume far above normal, a difference too small for anyone to act on, a test that could be stronger, and a weakness that was there before the change. (1) Boundary: for every value that crosses between two languages, systems or layers, compare what the writer really emits with what the reader accepts: parameter names and limits, timestamp precision, null, undefined, an empty string, a cleared number input, numbers that arrive as text. (2) Edges: month-end rollover, the first and last day of a range, float comparison exactly at a tolerance, stale high bits, empty and one-row input. (3) Part taken for the whole: saving, totalling, validating or paging from a filtered, searched or already cut list; a lookup bound or join that silently drops rows (NULL, blank or older ones) the caller still needs. (4) Freshness: a cache key names every input that changes the result (limit, scope, signed-in or simulated user); after a write, every other view holding that data refreshes; a slower, older reply cannot replace a newer one. (5) Reversal: a correction, undo, un-cancel, retry or one-to-many match undoes exactly what the original did, once. (6) Failing halfway: when each later step throws, what is already committed, still held (transaction, lock, credential) or wrongly reported as failed? (7) Migrations and generated files: a migration is tested on rows that existed before it; a generated file parses and does not overwrite another. (8) Two implementations of one rule (parser and display, client and server, validator and writer) agree on odd input: precedence, nesting, optional signs and digits."
ARL_LENS_UI="Review ONLY UI/view-layer correctness & regressions: view/component state, list/key identity, framework/API validity for the target platform, reuse/duplication, and that unrelated surfaces are not regressed. Then work through every numbered check below, one at a time; each is a class of defect that reviewers have approved here before, so do not stop at the first finding or approve before the last check. REJECT for a defect this change introduces that ordinary use will reach, and say how. Code that cannot do what it was added for counts too, such as a style, prop or handler the framework ignores. These stay non-blocking notes: malformed input that no caller sends, a volume far above normal, a difference too small for anyone to act on, a test that could be stronger, and a weakness that was there before the change. (1) Stuck state (the most common miss): list every flag, phase or lock the change sets or reads (busy, saving, pending, loading, blocked, confirm) and trace each way out: success, error, early return, a stale-request or generation mismatch, unmount, route change, and access or a lock changing mid-request. None may leave a control disabled, a dialog or spinner up, or the only recovery button hidden. Check that an unrelated load does not bump a shared request counter. (2) Reused and remounted views: a changed prop or route parameter reloads and resets the view; a remount agrees with state the server or a module kept; a value prefilled from the URL is not applied again after a submit. (3) Sibling views: after a save, every other panel showing that data refreshes. (4) Event order: setting a field from code fires its change handler; one gesture fires two handlers; a re-render removes the clicked element before an outside-click listener runs; a listener catches its descendants' events; a release arrives before its press; the first change event has no previous value. (5) Visibility: for each show, hide or empty condition, name the states it covers. An empty check counts every kind of content, and a message or way out is not inside the branch that hides it. (6) Framework contract: the exact shape a component prop takes, scoped styles against slotted children, a list container that needs real rows, a call that returns a new object instead of changing the old one, an overflow container that clips its own popup. (7) Layout: overlap, a resize that crosses a breakpoint, and hit targets measured from where the item is drawn."
# Two clauses below are load-bearing, both added 2026-09-08 from observed failures:
#
#   "State briefly what you checked" — a Gemini lens returned a 16-byte log
#   containing only 'VERDICT: APPROVE'. Contractually valid and, that time,
#   correct — but a verdict you cannot interrogate is close to no review at all,
#   and gives the author nothing to weigh when the lens is wrong.
#
#   The compile-claim clause — a codex lens REJECTed shipped, compiling code with
#   "PaletteKey cannot synthesize Hashable because RenditionTheme is not
#   Hashable". RenditionTheme is a String-raw-value enum, so Hashable IS
#   synthesized. This lens has a documented history of false "won't compile"
#   claims; it cannot build the repo and often cannot see the definitions it is
#   reasoning about. The clause narrows that without forbidding real findings.
ARL_LENS_RULES="Read ONLY the files this diff touches; do NOT explore unrelated code. Be concise, but ALWAYS state briefly what you checked and what you found before the verdict — a bare verdict with no reasoning is not a review, and will be treated as a failed one. You CANNOT build the repo here and you are seeing only part of it: do NOT assert a compile, type, or conformance error unless the diff itself plainly introduces it AND you can name the exact symbol and the rule it breaks. Remember that definitions, extensions and imports may live outside this diff, and that conformances are often synthesized rather than written (Swift derives Hashable/Equatable/Codable for enums with raw values and for structs whose members conform). If you are unsure whether something compiles, raise it as a question in your reasoning rather than as a REJECT. Reserve REJECT for a defect you can point at. End with a final line that is EXACTLY one of: 'VERDICT: APPROVE' or 'VERDICT: REJECT -- <one-line reason>'."

# Paths that make a diff worth the opt-in Gemini sidecar (gemini-sidecar.sh):
# migrations, SQL, schema and models, parsing and serialization, and sync, where
# Gemini caught most of what Codex approved (docs/gemini-blind-spots.md). Shell
# patterns matched with `case` against each path the diff touches, so `*`
# crosses "/". ARL_GEMINI_SIDECAR_PATHS replaces the whole list.
ARL_GEMINI_SIDECAR_PATHS_DEFAULT="*migration* *Migration* *migrate* *alembic* *.sql *schema* *Schema* *models* *model.* *Model.* *entity* *Entity* *serializ* *Serializ* *parse* *Parse* *parser* *Parser* *codable* *Codable* *decode* *Decode* *encode* *Encode* *sync* *Sync* *.prisma *dto.* *DTO*"

# Origin owners whose repos get the Gemini sidecar by default: Curran's own,
# "now with new limits" (2026-12-30): agy is confined and watched by
# agy_run.py, reads a curated copy, and an outside read is detected and the
# run discarded, not prevented. tuckermilling stays off. Set to empty to turn
# it off everywhere on a machine; unset means this default.
ARL_GEMINI_SIDECAR_OWNERS="${ARL_GEMINI_SIDECAR_OWNERS-curran-gehring}"

# With ARL_DELTA=1 every review numbers its blocking findings, so a later delta
# re-review can answer each one by id (review_delta.py).
ARL_DELTA_FINDING_RULE="Put each blocking finding on its own line that starts FINDING n: (FINDING 1:, FINDING 2:, ...), so a later re-review can answer each one by number."

# arl_gemini_sidecar_decision <repo_dir> — print "on: <why>" or "off: <why>",
# and succeed only for on. ARL_GEMINI_SIDECAR=1 or 0 always wins. Otherwise the
# owner decides: ARL_REPO_OWNER when a caller names it (a git archive extract
# has no origin), else the owner in repo_dir's origin URL. Any other value, or
# an owner that cannot be read, is off, so a repo is never switched on by guess.
# repo_dir must be the top of its own checkout: a folder inside another one (a
# review extract under a personal config repo) must not borrow that owner.
arl_gemini_sidecar_decision() {
  case "${ARL_GEMINI_SIDECAR:-}" in
    1) echo "on: ARL_GEMINI_SIDECAR=1"; return 0 ;;
    0) echo "off: ARL_GEMINI_SIDECAR=0"; return 1 ;;
    '') ;;
    *) echo "off: ARL_GEMINI_SIDECAR must be 0 or 1, not '$ARL_GEMINI_SIDECAR'"; return 1 ;;
  esac
  _arl_owner="${ARL_REPO_OWNER:-}" _arl_from="ARL_REPO_OWNER"
  if [ -z "$_arl_owner" ]; then
    _arl_from="origin"
    # A hook's GIT_DIR would point git at the pushing repo, not at repo_dir.
    _arl_pfx="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$1" rev-parse --show-prefix 2>/dev/null)" || {
      echo "off: repo_dir is not a git checkout, so its owner is unknown (set ARL_REPO_OWNER or ARL_GEMINI_SIDECAR=1)"; return 1; }
    [ -z "$_arl_pfx" ] || {
      echo "off: repo_dir is a folder inside another git checkout, so its owner is unknown (set ARL_REPO_OWNER or ARL_GEMINI_SIDECAR=1)"; return 1; }
    _arl_url="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$1" remote get-url origin 2>/dev/null)" || {
      echo "off: repo_dir has no origin remote, so its owner is unknown (set ARL_REPO_OWNER or ARL_GEMINI_SIDECAR=1)"; return 1; }
    _arl_u="${_arl_url%/}"; _arl_u="${_arl_u%.git}"; _arl_path=""
    case "$_arl_u" in
      *://*) _arl_rest="${_arl_u#*://}"; _arl_rest="${_arl_rest#*@}"
             case "$_arl_rest" in */*) _arl_path="${_arl_rest#*/}" ;; esac ;;
      [A-Za-z]:[/\\]*|/*|.*) ;;                    # a local path, not a hosted remote
      *:*) _arl_rest="${_arl_u#*@}"; _arl_path="${_arl_rest#*:}" ;;
    esac
    _arl_path="${_arl_path#/}"
    case "$_arl_path" in
      */*/*|'') _arl_owner="" ;;
      */?*) _arl_owner="${_arl_path%%/*}" ;;
      *) _arl_owner="" ;;
    esac
    [ -n "$_arl_owner" ] || {
      echo "off: could not read an owner from origin '$_arl_url'"; return 1; }
  fi
  _arl_lc="$(printf '%s' "$_arl_owner" | tr '[:upper:]' '[:lower:]')"
  for _arl_o in $ARL_GEMINI_SIDECAR_OWNERS; do
    [ "$_arl_lc" = "$_arl_o" ] && { echo "on: $_arl_from owner $_arl_owner is personal"; return 0; }
  done
  if [ -z "$ARL_GEMINI_SIDECAR_OWNERS" ]; then
    echo "off: no owner gets the sidecar by default (ARL_GEMINI_SIDECAR_OWNERS is empty); $_arl_from owner $_arl_owner; set ARL_GEMINI_SIDECAR=1 for one run"
    return 1
  fi
  echo "off: $_arl_from owner $_arl_owner is not in ARL_GEMINI_SIDECAR_OWNERS (set ARL_GEMINI_SIDECAR=1 to run it)"
  return 1
}

# Appended to ARL_LENS_RULES for Claude reviewers only (Curran 2026-12-28). In
# replay, Claude saw most of what Codex caught and filed it as a note ("latent",
# "documented", "no ordinary path"); with this rule Sonnet caught 15 of 18
# Codex-only runs, as many as Codex. Codex already blocks on its checks, so it
# does not get the rule. docs/reviewer-blind-spots.md, arm B.
ARL_LENS_RULES_CLAUDE="Any finding that matches one of your brief's numbered checks is blocking, even when you judge it unlikely, latent, documented elsewhere or older than this change. Only findings outside those checks may be notes."

# --- shared safety preamble -------------------------------------------------
# Every backend takes <diff_path> <out_prefix> and then cds to the repo. Both
# paths must therefore be made absolute BEFORE that cd, and the two reasons are
# not symmetric:
#
#   DIFF relative -> fails to open from inside the repo, and neither `cat` nor
#   `awk` failing aborts under `set -u`. The reviewer receives an EMPTY diff,
#   and a model with nothing to criticize can answer APPROVE. That is a
#   fail-OPEN in a gate whose only job is to catch bad changes.
#
#   OUT relative -> logs land under the repo while the caller reads them from
#   its own directory, so a lens that genuinely APPROVED is scored as "produced
#   no verdict". Fails closed, but costs a whole review round to diagnose.
#
# These live here, beside the lens prompts, for the same stated reason those do:
# several drifting copies of a safety gate's argument handling is how the gate
# quietly stops protecting one of its backends.

# arl_abs <path> — print <path> resolved against $PWD if it is relative.
# Git Bash passes Windows-style absolute paths through unchanged, so C:/x and
# C:\x must count as absolute; treating them as relative would produce
# "$PWD/C:/x" and silently lose the file.
arl_abs() {
  case "$1" in
    /*|[A-Za-z]:[/\\]*) printf '%s\n' "$1" ;;
    *)                  printf '%s/%s\n' "$PWD" "$1" ;;
  esac
}

# Every Python the gate runs writes UTF-8. On Windows its stdout is otherwise the
# console code page (cp1252), and a model reply holding a character outside it
# (U+201F from a smart-quote diff) raised UnicodeEncodeError, so a finished review
# was logged as a failed lens. The logs are read as UTF-8 everywhere.
export PYTHONIOENCODING=utf-8

# arl_pick_python — print the first interpreter that actually RUNS.
# Resolving is not enough: on Windows `python3` is usually the App Execution
# Alias stub, which satisfies `command -v` and then fails at launch with
# 0x80070003. Trusting it turns a broken environment into three REJECTs that
# read like real review findings. ARL_PYTHON overrides the search.
arl_pick_python() {
  _arl_py=""
  for _arl_cand in ${ARL_PYTHON:-} python3 python py; do
    [ -n "$_arl_cand" ] || continue
    command -v "$_arl_cand" >/dev/null 2>&1 || continue
    "$_arl_cand" -c 'pass' >/dev/null 2>&1 || continue
    _arl_py="$_arl_cand"; break
  done
  [ -n "$_arl_py" ] || return 1
  printf '%s\n' "$_arl_py"
}

# arl_clear_logs <out_prefix> <lens>... — clear the lens logs this invocation
# owns, and return non-zero if a previous run's verdict survives.
#
# Must be called BEFORE any preflight check that can exit. Callers ask only
# whether a VERDICT line exists and suppress the backend's stderr, so a stale
# `VERDICT: APPROVE` left behind by an early exit is read as this run's verdict
# — passing a diff nobody reviewed. The fix-then-rerun loop reuses one
# out-prefix by design, which is exactly when that happens.
#
# Verifying rather than trusting the truncation is the point: `: >` can fail on
# a read-only parent, and `|| true` would turn that into a silent fail-open.
# arl_review_input <diff> — what a reviewer reads as its diff: the diff itself,
# after ARL_DELTA_PREFIX when the panel runs this lens as a delta re-review
# (review_delta.py: the lens's open findings, the files the pull request
# changes, and the chain so far). Every backend reads its diff through this.
arl_review_input() {
  if [ -n "${ARL_DELTA_PREFIX:-}" ]; then
    cat -- "$ARL_DELTA_PREFIX" || return 1
  fi
  cat -- "$1"
}

# arl_lock_prefix <out_prefix> — take an exclusive lock on an out-prefix.
# arl_unlock_prefix                — release it (call from an EXIT trap).
#
# Two runs sharing one prefix interleave their lens logs, and the aggregate is
# then read from a mixture of both — which can approve the wrong diff. The
# canonical entry point (review-gate.sh) uses mktemp so its runs never collide,
# and the documented protocol is one diff at a time, so this only bites when a
# prefix is passed by hand twice. Cheap to make impossible, though, and the
# failure it prevents is silent.
#
# mkdir is the lock because it is atomic on every filesystem we care about. The
# top-level runner locks and exports ARL_PREFIX_LOCK_HELD so the backends it
# launches under the same prefix do not deadlock against their own parent.
#
# That variable holds the PREFIX, not a boolean. A bare flag would disable
# locking for any prefix once set — so a value inherited from an unrelated
# parent, or left in an interactive shell by a crashed run, would silently turn
# locking off for every standalone review afterwards. Naming the prefix means an
# inherited value can only ever suppress the lock it actually describes.
arl_lock_prefix() {
  [ "${ARL_PREFIX_LOCK_HELD:-}" != "$1" ] || return 0
  ARL_PREFIX_LOCK_DIR="$1.lock"
  if ! mkdir "$ARL_PREFIX_LOCK_DIR" 2>/dev/null; then
    echo "arl: another review already holds the out-prefix $1" >&2
    echo "arl: give this run a different out-prefix, or remove $ARL_PREFIX_LOCK_DIR if a previous run crashed." >&2
    ARL_PREFIX_LOCK_DIR=""
    return 1
  fi
  ARL_PREFIX_LOCK_HELD="$1"
  export ARL_PREFIX_LOCK_HELD
}

arl_unlock_prefix() {
  [ -n "${ARL_PREFIX_LOCK_DIR:-}" ] || return 0
  rmdir "$ARL_PREFIX_LOCK_DIR" 2>/dev/null || true
  ARL_PREFIX_LOCK_DIR=""
}

# arl_require_diff <path> — the diff must exist AND contain patch content.
#
# `[ -f ]` alone passes a zero-byte or truncated file, which then reaches the
# reviewer as an empty diff — and a model with nothing to criticize can answer
# APPROVE. Same fail-open as a relative path that failed to open, reached by a
# different route: an interrupted `git diff > file`, a diff of an empty range,
# or an scp that produced the file before its contents.
arl_require_diff() {
  [ -f "$1" ] || { echo "arl: no such diff: $1" >&2; return 1; }
  grep -qE '^(diff --git |--- |\+\+\+ |@@ )' "$1" 2>/dev/null || {
    echo "arl: $1 contains no diff content; refusing to review nothing" >&2
    return 1; }
}

arl_clear_logs() {
  _arl_out="$1"; shift
  for _arl_lens in "$@"; do
    _arl_log="${_arl_out}.${_arl_lens}.log"
    : > "$_arl_log" 2>/dev/null || rm -f "$_arl_log" 2>/dev/null || true
    if [ -e "$_arl_log" ] && grep -qE '^[[:space:]]*VERDICT[[:space:]]*:' "$_arl_log" 2>/dev/null; then
      echo "arl: cannot clear a stale verdict in $_arl_log; refusing to run" >&2
      return 1
    fi
  done
}

# --- repository review rules -------------------------------------------------
# A lens that judges a diff against only its general knowledge passes changes
# that break rules the repository has already paid to learn. A repo states those
# rules in REVIEW-RULES.md at its root:
#
#   # Anything before the first "## " heading is for people and is never sent.
#
#   ## Postgres reads
#   paths: backend/*.py *.sql
#
#   - Every read connection runs in autocommit; an open read transaction
#     blocks the minute writer.
#
# Each "## " section must begin (blank lines aside) with a `paths:` line of
# space-separated shell patterns, matched against repo-relative paths with
# `case`, so `*` also matches across "/" and `paths: *` applies to every diff.
# "### " headings stay inside their section. A section is sent when any of its
# patterns matches any path the diff touches (old or new name). Reviewers that
# cannot browse the repo would never go looking for the file, so the selected
# sections travel in the prompt, appended to the caller's context.
#
# Misconfiguration fails the review rather than skipping the rule: a rule that
# silently stops applying is the failure this exists to prevent.

# arl_changed_paths <diff> — print each path the diff touches, sorted, unique.
# Reads file headers only: `diff --git a/P b/P` (binary and mode-only changes
# have no ---/+++ lines), rename/copy from/to, and ---/+++ lines before a
# file's first hunk. Inside a hunk, a removed line "-- a/x" reads "--- a/x" and
# must not count as a header. Git C-quotes a path with non-ASCII bytes or
# special characters ("caf\303\251.png"); those are decoded to the real bytes.
# A `diff --git` block that yields no path fails with a message, because a
# file the reader cannot name is a file whose rules would silently drop out.
#
# The awk tags each path R: (raw) or Q: (quoted, escapes rewritten for
# printf %b), and the shell decodes the Q: ones, since awk cannot portably
# print a byte above 127. A path containing a newline is not supported.
arl_changed_paths() {
  _arl_raw="$(awk '
    # Rewrite the inside of a git-quoted string for printf %b: \NNN octal
    # becomes \0NNN, \" becomes ", and \\, \t, \n and the rest pass through.
    function unq(s,   out, i, c, n) {
      s = substr(s, 2, length(s) - 2); n = length(s); out = ""
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\\" && i < n) {
          c = substr(s, i + 1, 1)
          if (c ~ /[0-7]/) { out = out "\\0" substr(s, i + 1, 3); i += 3 }
          else if (c == "\"") { out = out "\""; i++ }
          else { out = out "\\" c; i++ }
        } else out = out c
      }
      return out
    }
    # Index of the quote closing the quoted string that starts at s[1].
    function qend(s,   i, c) {
      for (i = 2; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") i++
        else if (c == "\"") return i
      }
      return 0
    }
    # emit(path, prefixed): prefixed paths carry git'\''s a/ or b/.
    function emit(p, prefixed,   tag) {
      tag = "R:"
      if (p ~ /^".*"$/) { p = unq(p); tag = "Q:" }
      if (p == "/dev/null" || p == "") return
      if (prefixed && p !~ /^[ab]\//) return
      if (prefixed) p = substr(p, 3)
      print tag p; got = 1
    }
    function check() {
      if (block && !got) { print "arl: cannot read a path from the diff header: " hdr > "/dev/stderr"; bad = 1 }
    }
    { sub(/\r$/, "") }
    NR == 1 || /^diff / { header = 1 }
    /^@@/ { header = 0; next }
    !header { next }
    /^diff --git / {
      check(); block = 1; got = 0; hdr = $0
      rest = substr($0, 12); n = length(rest)
      if (substr(rest, 1, 1) == "\"") {
        j = qend(rest)
        if (j) { emit(substr(rest, 1, j), 1); emit(substr(rest, j + 2), 1) }
      } else if ((j = index(rest, " \"b/")) > 0) {
        emit(substr(rest, 1, j - 1), 1); emit(substr(rest, j + 1), 1)
      } else if ((n - 5) % 2 == 0) {
        half = (n - 5) / 2
        a = substr(rest, 3, half)
        if (substr(rest, 1, 2) == "a/" && substr(rest, half + 3, 3) == " b/" && a == substr(rest, half + 6))
          emit("a/" a, 1)
      }
      next
    }
    /^(rename|copy) (from|to) / { p = $0; sub(/^[a-z]+ [a-z]+ /, "", p); emit(p, 0); next }
    /^(---|\+\+\+) / {
      p = substr($0, 5)
      if (p !~ /^"/) sub(/\t.*$/, "", p)   # a trailing timestamp; quoted paths escape their tabs
      emit(p, p != "/dev/null" && p ~ /^"?[ab]\//)
    }
    END { check(); if (bad) exit 3 }
  ' "$1")" || return 1

  printf '%s\n' "$_arl_raw" | while IFS= read -r _arl_p; do
    case "$_arl_p" in
      Q:*) printf '%b\n' "${_arl_p#Q:}" ;;
      R:*) printf '%s\n' "${_arl_p#R:}" ;;
    esac
  done | sort -u
}

# _arl_rules_match <patterns> <paths> — succeed if any pattern matches any
# path. Runs in a subshell so `set -f` (no expansion of the patterns against
# the current directory) cannot leak into the caller.
_arl_rules_match() (
  set -f
  for _arl_pat in $1; do
    while IFS= read -r _arl_p; do
      # shellcheck disable=SC2254  # the pattern is meant to match
      case "$_arl_p" in $_arl_pat) exit 0 ;; esac
    done <<ARL_PATHS
$2
ARL_PATHS
  done
  exit 1
)

# arl_with_repo_rules <context> <diff> <repo> — print <context> followed by the
# REVIEW-RULES.md sections that match <diff>, or <context> unchanged when none
# match or the repo has no rules file. ARL_RULES_FILE names the file instead
# (review-gate.sh points it at the base commit's copy). ARL_RULES_MAX_BYTES
# (default 12000) caps the selected sections, because codex takes its prompt
# on argv and Windows caps a command line near 32 KB. Returns non-zero, with a
# message on stderr, on a malformed file or an oversized selection.
arl_with_repo_rules() {
  _arl_ctx="$1"
  _arl_rf="${ARL_RULES_FILE:-$3/REVIEW-RULES.md}"
  # `-e` is false for a dangling symlink, which is broken rules, not none.
  if [ -z "${ARL_RULES_FILE:-}" ] && [ ! -e "$_arl_rf" ] && [ ! -L "$_arl_rf" ]; then
    printf '%s' "$_arl_ctx"; return 0
  fi
  # Present but unusable is not absent: the loop below would read nothing from
  # it and the review would run without the rules.
  [ -f "$_arl_rf" ] && [ -r "$_arl_rf" ] || {
    echo "arl: review rules file is missing, not a file, or unreadable: $_arl_rf" >&2; return 1; }
  # Read it whole, checked, before parsing: a redirect on the loop below would
  # fail silently if the file went away after the checks above.
  _arl_text="$(cat -- "$_arl_rf")" || {
    echo "arl: could not read review rules file: $_arl_rf" >&2; return 1; }
  _arl_max="${ARL_RULES_MAX_BYTES:-12000}"
  # At most 9 digits, so the shell's integer comparison cannot overflow.
  case "$_arl_max" in
    ''|*[!0-9]*|??????????*) _arl_max_ok=0 ;;
    *) [ "$_arl_max" -gt 0 ] && _arl_max_ok=1 || _arl_max_ok=0 ;;
  esac
  [ "$_arl_max_ok" = 1 ] || {
    echo "arl: ARL_RULES_MAX_BYTES must be a whole number from 1 to 999999999, got '$_arl_max'" >&2; return 1; }
  _arl_paths="$(arl_changed_paths "$2")" || return 1
  # Hunks with no file header pass arl_require_diff but name no file, and no
  # pattern, `*` included, can match nothing.
  [ -n "$_arl_paths" ] || { echo "arl: no file path could be read from $2" >&2; return 1; }
  _arl_cr="$(printf '\r')"

  _arl_sel=""; _arl_sec=""; _arl_title=""; _arl_want=0; _arl_n=0; _arl_state=preamble
  while IFS= read -r _arl_line || [ -n "$_arl_line" ]; do
    _arl_n=$((_arl_n + 1))
    _arl_line="${_arl_line%"$_arl_cr"}"
    case "$_arl_line" in
      '## '*)
        if [ "$_arl_state" = paths ]; then
          echo "arl: $_arl_rf:$_arl_n: '$_arl_title' must begin with a paths: line" >&2; return 1
        fi
        [ "$_arl_want" = 1 ] && _arl_sel="$_arl_sel$_arl_title
$_arl_sec
"
        _arl_title="$_arl_line"; _arl_sec=""; _arl_want=0; _arl_state=paths
        continue ;;
    esac
    case "$_arl_state" in
      preamble) continue ;;
      paths)
        case "$_arl_line" in
          '') continue ;;
          paths:*)
            _arl_pats="${_arl_line#paths:}"
            # shellcheck disable=SC2086  # word-splitting to test for a pattern; globbing is off
            [ -n "$(set -f; printf '%s' $_arl_pats)" ] || {
              echo "arl: $_arl_rf:$_arl_n: '$_arl_title' has an empty paths: line" >&2; return 1; }
            _arl_rules_match "$_arl_pats" "$_arl_paths" && _arl_want=1
            _arl_state=body
            continue ;;
          *)
            echo "arl: $_arl_rf:$_arl_n: '$_arl_title' must begin with a paths: line" >&2; return 1 ;;
        esac ;;
    esac
    _arl_sec="$_arl_sec$_arl_line
"
  done <<<"$_arl_text"
  if [ "$_arl_state" = paths ]; then
    echo "arl: $_arl_rf: '$_arl_title' must begin with a paths: line" >&2; return 1
  fi
  [ "$_arl_want" = 1 ] && _arl_sel="$_arl_sel$_arl_title
$_arl_sec
"

  [ -n "$_arl_sel" ] || { printf '%s' "$_arl_ctx"; return 0; }
  _arl_size="$(printf '%s' "$_arl_sel" | wc -c | tr -d ' ')"
  if [ "$_arl_size" -gt "$_arl_max" ]; then
    echo "arl: the rules selected from $_arl_rf are $_arl_size bytes, over ARL_RULES_MAX_BYTES=$_arl_max; narrow their paths: patterns or shorten them" >&2
    return 1
  fi
  printf '%s%sRepository review rules (from REVIEW-RULES.md; only the sections whose paths match this diff). They record defects this repository has already shipped or caught. Apply the ones within your lens: a change that breaks one is a defect, so REJECT it and name the rule.\n\n%s' \
    "$_arl_ctx" "${_arl_ctx:+

}" "$_arl_sel"
}
