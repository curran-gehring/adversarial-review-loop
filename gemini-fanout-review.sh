#!/usr/bin/env bash
# Parallel scoped adversarial review via the Antigravity CLI (`agy`).
# usage: gemini-fanout-review.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# Same contract as fanout-review.sh / claude-fanout-review.sh / openrouter-*:
#   writes <out_prefix>.{correctness,data,ui}.log, each ending in a VERDICT line.
#   Aggregate APPROVE iff all three APPROVE.
#
# Why this backend exists: it puts Gemini lenses on the Google AI Pro / Ultra
# subscription instead of metered OpenRouter tokens. Google shut the personal
# tier of `gemini` (Gemini CLI) off on 2026-06-18 — it now answers OAuth with
# IneligibleTierError/UNSUPPORTED_CLIENT — and Antigravity CLI is the supported
# replacement for individual plans. So this is the gemini backend; there is no
# working `gemini`-CLI equivalent to fall back to.
#
# Like the openrouter backend and unlike the codex one, the reviewer does not
# read the repo: agy runs in an empty directory with no tool permissions
# granted, and the prompt says it has no tools, so the current contents of
# every file the diff touches are inlined below the diff.
#
# env:
#   ARL_GEMINI_MODEL     agy model id (default gemini-4-neon-high).
#                        `agy models` lists valid ids.
#   ARL_GEMINI_BIN       CLI to invoke (default agy)
#   ARL_GEMINI_TIMEOUT   per-lens timeout, agy duration syntax (default 10m)
#   ARL_GEMINI_MAX_BYTES cap on total inlined file bytes (default 400000)
#   ARL_LENSES           which lenses to run (default "correctness data ui")
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lenses.sh
. "$here/lenses.sh"

DIFF="${1:?usage: gemini-fanout-review.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-$PWD}"

BIN="${ARL_GEMINI_BIN:-agy}"
MODEL="${ARL_GEMINI_MODEL:-gemini-4-neon-high}"
TIMEOUT="${ARL_GEMINI_TIMEOUT:-10m}"
MAX_BYTES="${ARL_GEMINI_MAX_BYTES:-400000}"

# Absolute before anything cds or exits — see the rationale on arl_abs in
# lenses.sh, which is the single copy all four backends now share.
DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"
# A BIN given as a path (./bin/agy) is relative to the caller too, and agy runs
# from its own empty directory; a bare name still resolves through PATH.
case "$BIN" in */*|*\\*) BIN="$(arl_abs "$BIN")" ;; esac

# Which lenses this invocation runs. The panel runner sets this to a single
# lens so different lenses can run on different reviewer families; default is
# all three, so every existing caller is unaffected.
ARL_LENSES="${ARL_LENSES:-correctness data ui}"
for _lens in $ARL_LENSES; do
  case "$_lens" in
    correctness|data|ui) ;;
    *) echo "gemini-fanout: unknown lens: $_lens" >&2; exit 2 ;;
  esac
done

# Claim the prefix before touching any log under it. A no-op when a parent
# runner already holds it — the usual case, since the panel launches us.
arl_lock_prefix "$OUT" || exit 2
trap 'arl_unlock_prefix' EXIT

# Clear the logs this invocation owns BEFORE any preflight check can exit, and
# stop outright if a stale verdict survives — see arl_clear_logs in lenses.sh.
arl_clear_logs "$OUT" $ARL_LENSES || exit 2

# Fail fast at the boundary: a missing CLI or diff must not surface as three
# REJECTs that read like the reviewer found real bugs.
BIN_PATH="$(command -v "$BIN" 2>/dev/null)" || {
  echo "gemini-fanout: '$BIN' not found on PATH (install: winget install Google.AntigravityCLI)" >&2; exit 2; }
arl_require_diff "$DIFF" || exit 2

# The repo's review rules join the context before the cd, while a relative repo
# path still resolves — see arl_with_repo_rules in lenses.sh.
EXTRA="$(arl_with_repo_rules "$EXTRA" "$DIFF" "$REPO")" || exit 2

PY="$(arl_pick_python)" || {
  echo "gemini-fanout: no working Python found (tried ${ARL_PYTHON:+$ARL_PYTHON }python3 python py); set ARL_PYTHON" >&2; exit 2; }

cd "$REPO" || { echo "gemini-fanout: cannot cd to repo: $REPO" >&2; exit 2; }

tmp="$(mktemp -d)"
# Replaces the unlock-only trap set above; it must still release the lock, or a
# standalone run leaks its prefix lock and the next one refuses to start.
trap 'rm -rf "$tmp"; arl_unlock_prefix' EXIT
chmod 700 "$tmp"

# --- context: the diff, plus current contents of the files it touches --------
ctx="$tmp/context.txt"
{
  [ -n "${ARL_DELTA_PREFIX:-}" ] && cat -- "$ARL_DELTA_PREFIX"
  printf 'Unified diff under review:\n\n'
  cat "$DIFF"

  budget="$MAX_BYTES"
  # Paths from the "+++ b/path" lines; /dev/null marks a deletion.
  # Taken from the rest of the line rather than $2, which stops at the first
  # space and would silently drop "b/My Folder/File.swift" from the context.
  awk '/^\+\+\+ /{
         p = $0
         sub(/^\+\+\+ /, "", p)     # strip the marker
         sub(/\t.*$/,    "", p)     # strip a trailing timestamp, if any
         if (p == "/dev/null") next
         sub(/^b\//, "", p)
         print p
       }' "$DIFF" \
    | sort -u | while IFS= read -r f; do
      [ -f "$f" ] || continue
      size=$(wc -c < "$f" | tr -d ' ')
      printf '\n\n--- current contents of %s ---\n' "$f"
      if [ "$size" -gt "$budget" ]; then
        head -c "$budget" "$f"
        printf '\n[TRUNCATED: %s is %s bytes; inline budget exhausted]\n' "$f" "$size"
        budget=0
      else
        cat "$f"
        budget=$((budget - size))
      fi
      [ "$budget" -le 0 ] && break
    done
} > "$ctx"

# Belt and braces on the same failure class: whatever went wrong upstream, never
# let a context that does not actually contain the diff reach a reviewer.
grep -q '^\(diff --git\|--- \|+++ \|@@ \)' "$ctx" 2>/dev/null || {
  echo "gemini-fanout: built an empty or diff-less context from $DIFF; refusing to review nothing" >&2
  exit 3; }

# --- one lens ---------------------------------------------------------------
run() {
  local name="$1" lens="$2"
  local log="${OUT}.${name}.log"
  local msg="$tmp/${name}.ndjson" body="$tmp/${name}.out"

  # The prompt goes down stdin as a stream-json message, never on argv: `agy -p`
  # takes its prompt as an argument and Windows caps a command line near 32 KB,
  # far below a real diff plus its inlined files.
  ARL_LENS_NAME="$name" ARL_LENS_TEXT="$lens" ARL_EXTRA="$EXTRA" \
  ARL_RULES="$ARL_LENS_RULES" ARL_CTX="$ctx" ARL_MSG="$msg" \
  "$PY" -c '
import json, os
prompt = "\n\n".join(x for x in [
    "You are the %s lens of a parallel adversarial code review." % os.environ["ARL_LENS_NAME"],
    "You have no tools in this review: you cannot run commands or tests, open files, or search, "
    "and there is no workspace. Everything you need, the diff and the current contents of every "
    "file it touches, is inlined below. Review that text and answer in text alone.",
    os.environ["ARL_LENS_TEXT"],
    ("Extra context: " + os.environ["ARL_EXTRA"]) if os.environ.get("ARL_EXTRA") else "",
    os.environ["ARL_RULES"],
    open(os.environ["ARL_CTX"], encoding="utf-8", errors="replace").read(),
] if x)
with open(os.environ["ARL_MSG"], "w", encoding="utf-8") as fh:
    # One NDJSON message, one turn. ensure_ascii keeps it single-line-safe.
    fh.write(json.dumps({"event": "user", "message": {"content": prompt}}) + "\n")
' 2>>"$log" || {
    printf 'VERDICT: REJECT -- gemini %s lens could not build its request\n' "$name" >> "$log"; return; }

  # agy starts in an empty directory of its own, never the repo. Started in the
  # repo, the agent tries to run the tests, print mode denies the command, and
  # the turn ends with no review (agy 1.3.3, 2026-10-12). It needs no
  # workspace: the files the diff touches are already in the prompt.
  local ws="$tmp/workspace-${name}"
  mkdir "$ws" || {
    printf 'VERDICT: REJECT -- gemini %s lens could not create its empty workspace\n' "$name" >> "$log"; return; }
  # agy_run.py starts agy confined (the settings proven on agy 1.6.6) and kills
  # it on any tool beyond reading and searching that workspace. Its status
  # lines, not agy's exit code, decide: agy can exit 0 on a turn that failed.
  local resp="$tmp/${name}.resp" parsed violation status rc
  parsed="$("$PY" "$here/agy_run.py" run --bin "$BIN_PATH" --model "$MODEL" --timeout "$TIMEOUT" \
      --workspace "$ws" --home "${HOME:-}" --stdin "$msg" --stream "$body" --response "$resp" \
      2>>"$log")" || parsed="status=NONE"
  violation="$(printf '%s\n' "$parsed" | sed -n 's/^violation=//p')"
  status="$(printf '%s\n' "$parsed" | sed -n 's/^status=//p')"
  printf '%s\n' "$parsed" | sed -nE 's/^(lookups|denied|denied_tools|usage)=/GEMINI_\1: /p' >> "$log"
  if [ -n "$violation" ]; then
    printf 'GEMINI_ALERT: agy was stopped and its review discarded: %s\n' "$violation" >> "$log"
    printf 'gemini-fanout: ALERT %s lens: %s\n' "$name" "$violation" >&2
    printf '\nVERDICT: REJECT -- gemini %s lens failed to run (agy watcher: %s)\n' "$name" "$violation" >> "$log"
    return
  fi
  rc="$(printf '%s\n' "$parsed" | sed -n 's/^exit=//p')"
  if [ -n "$rc" ] && [ "$rc" != 0 ]; then
    head -c 2000 "$body" >> "$log" 2>/dev/null
    printf '\nVERDICT: REJECT -- gemini %s lens failed to run (agy exit %s)\n' "$name" "$rc" >> "$log"
    return
  fi
  if [ "$status" != SUCCESS ]; then
    head -c 2000 "$body" >> "$log" 2>/dev/null
    printf '\nagy reported status %s\n' "${status:-<missing>}" >> "$log"
    printf '\nVERDICT: REJECT -- gemini %s lens did not return a successful result\n' "$name" >> "$log"
    return
  fi
  cat "$resp" >> "$log"

  # Fail closed: a lens that emitted no verdict is a failed review, not a pass.
  grep -qE '^[[:space:]]*VERDICT[[:space:]]*:' "$log" 2>/dev/null \
    || printf '\nVERDICT: REJECT -- gemini %s lens emitted no verdict\n' "$name" >> "$log"
}

for _lens in $ARL_LENSES; do          # names validated, logs cleared, above
  case "$_lens" in
    correctness) run correctness "$ARL_LENS_CORRECTNESS" & ;;
    data)        run data        "$ARL_LENS_DATA" & ;;
    ui)          run ui          "$ARL_LENS_UI" & ;;
  esac
done
wait

echo "FANOUT_DONE"
