#!/usr/bin/env bash
# Opt-in, low-usage Gemini reviewer: the data and ui briefs in ONE agy call.
# usage: gemini-sidecar.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# Gemini left the default panel on 2026-12-23 because agy's quota is small. A
# real review (tucker_bi #1134, data + ui, each split in two) used ~350k
# tokens, 75% of them input, mostly whole files inlined once per lens and partly
# again per split. This reviewer sends far less, by rule:
#   - one call covers both briefs, so each file travels once;
#   - each hunk goes with its enclosing function or class, not the whole file
#     (gemini_sidecar.py trim: a script decides, never a model, so Gemini's
#     view stays independent of the author and the other reviewers);
#   - with ARL_REVIEW_KEY set, a re-review sends only what changed since the
#     version Gemini last reviewed, plus its own earlier findings to confirm;
#   - it runs only when the diff touches a data-risk path.
# panel-review.sh runs it beside the normal panel when ARL_GEMINI_SIDECAR=1.
#
# Writes <out_prefix>.gemini-sidecar.log, whose last GEMINI_SIDECAR: line is:
#   GEMINI_SIDECAR: APPROVE
#   GEMINI_SIDECAR: REJECT -- <reason>          a review Gemini wrote
#   GEMINI_SIDECAR: SKIPPED -- <reason>         no data-risk path touched
#   GEMINI_SIDECAR: DID-NOT-RUN -- Gemini reviewer did not run: <reason>
# Only a REJECT changes the panel's verdict. agy failing (quota, outage, no
# result event, no verdict) is DID-NOT-RUN, never a REJECT, and there is no
# OpenRouter fallback: that would be metered money. The model's own VERDICT
# lines are quoted with "| " in this log, so a script that globs every log for
# ^VERDICT: does not count Gemini's text as a fourth lens.
#
# env:
#   ARL_GEMINI_BIN                CLI to invoke (default agy)
#   ARL_GEMINI_MODEL              agy model id (default gemini-4-neon-high)
#   ARL_GEMINI_TIMEOUT            per-call timeout, agy duration syntax (default 15m)
#   ARL_GEMINI_SIDECAR_MAX_BYTES  split the request by file above this (default 300000)
#   ARL_GEMINI_SIDECAR_PATHS      data-risk path patterns (default in lenses.sh)
#   ARL_REVIEW_KEY                names the change across re-reviews, e.g. repo#PR
#   ARL_GEMINI_STATE_DIR          where re-review state lives
#                                 (default ${XDG_CACHE_HOME:-~/.cache}/arl/gemini)
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lenses.sh
. "$here/lenses.sh"

DIFF="${1:?usage: gemini-sidecar.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-$PWD}"

BIN="${ARL_GEMINI_BIN:-agy}"
MODEL="${ARL_GEMINI_MODEL:-gemini-4-neon-high}"
TIMEOUT="${ARL_GEMINI_TIMEOUT:-15m}"
MAX_BYTES="${ARL_GEMINI_SIDECAR_MAX_BYTES:-300000}"

DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"
REPO="$(arl_abs "$REPO")"
case "$BIN" in */*|*\\*) BIN="$(arl_abs "$BIN")" ;; esac
LOG="$OUT.gemini-sidecar.log"

arl_lock_prefix "$OUT" || exit 2
tmp=""; key_lock=""
trap '[ -n "$tmp" ] && rm -rf "$tmp"; [ -n "$key_lock" ] && rmdir "$key_lock" 2>/dev/null; arl_unlock_prefix' EXIT
: > "$LOG" 2>/dev/null || { echo "gemini-sidecar: cannot write $LOG" >&2; exit 2; }

finish() {
  printf 'GEMINI_SIDECAR: %s\n' "$1" >> "$LOG"
  printf 'gemini sidecar: %s\n' "$1"
  exit 0
}
did_not_run() { finish "DID-NOT-RUN -- Gemini reviewer did not run: $1"; }

arl_require_diff "$DIFF" 2>>"$LOG" || did_not_run "the diff is missing or holds no patch"
# Everything below reads one private copy, so the version Gemini reviews is the
# version saved as reviewed, even if the caller's file is rewritten meanwhile.
tmp="$(mktemp -d)"; chmod 700 "$tmp"
cp "$DIFF" "$tmp/review.diff" 2>>"$LOG" || did_not_run "could not copy the diff"
DIFF="$tmp/review.diff"
arl_require_diff "$DIFF" 2>>"$LOG" || did_not_run "the diff changed into one that holds no patch"
paths="$(arl_changed_paths "$DIFF" 2>>"$LOG")" || did_not_run "could not read the paths the diff touches"
pats="${ARL_GEMINI_SIDECAR_PATHS:-$ARL_GEMINI_SIDECAR_PATHS_DEFAULT}"
_arl_rules_match "$pats" "$paths" \
  || finish "SKIPPED -- Gemini reviewer skipped: the diff touches no data-risk path (ARL_GEMINI_SIDECAR_PATHS)"

command -v "$BIN" >/dev/null 2>&1 || did_not_run "'$BIN' is not on PATH"
PY="$(arl_pick_python)" || did_not_run "no working Python (set ARL_PYTHON)"
case "$MAX_BYTES" in ''|*[!0-9]*) did_not_run "ARL_GEMINI_SIDECAR_MAX_BYTES is not a whole number" ;; esac
# The repository's rules on their own, so a change to them alone can be told
# apart from a change to the caller's context.
REPO_RULES="$(arl_with_repo_rules "" "$DIFF" "$REPO" 2>>"$LOG")" \
  || did_not_run "the repository review rules could not be read"

# Re-review state belongs to one review at a time. A second review of the same
# key while one runs neither reads nor writes it: it reviews in full, so two
# versions can never be saved as one. A lock left by a crash only costs full
# reviews until it is removed; the log names it.
key="${ARL_REVIEW_KEY:-}"; sdir=""; key_note=""
if [ -n "$key" ]; then
  state_root="${ARL_GEMINI_STATE_DIR:-${XDG_CACHE_HOME:-${HOME:-}/.cache}/arl/gemini}"
  sdir="$("$PY" "$here/gemini_sidecar.py" state-dir --root "$state_root" --key "$key" 2>>"$LOG")" \
    || did_not_run "could not name the state folder for key $key"
  mkdir -p "$state_root" 2>>"$LOG"
  if mkdir "$sdir.lock" 2>/dev/null; then
    key_lock="$sdir.lock"
  else
    key_note="another review of this key holds $sdir.lock; full review, state left alone (remove the lock if no review is running)"
    key=""; sdir=""
  fi
fi

ARL_LENS_DATA="$ARL_LENS_DATA" ARL_LENS_UI="$ARL_LENS_UI" ARL_EXTRA="$EXTRA" ARL_REPO_RULES="$REPO_RULES" \
ARL_RULES="$ARL_LENS_RULES" \
  "$PY" "$here/gemini_sidecar.py" prepare --diff "$DIFF" --repo "$REPO" --work "$tmp/w" \
    --state-root "${state_root:-}" --key "$key" --max-bytes "$MAX_BYTES" --model "$MODEL" 2>>"$LOG" \
  || did_not_run "could not build the request"

plan="$tmp/w/plan.env"
field() { sed -n "s/^$1=//p" "$plan"; }
mode="$(field mode | head -1)"
nparts="$(field part | wc -l | tr -d ' ')"
{
  printf 'gemini sidecar: model %s, mode: %s, repo_dir holds the %s of the change, %s request(s)\n' \
    "$MODEL" "$mode" "$(field orientation | head -1)" "$nparts"
  [ -n "${ARL_REVIEW_KEY:-}" ] && printf 'review key: %s\n' "$ARL_REVIEW_KEY"
  [ -n "$key_note" ] && printf 'note: %s\n' "$key_note"
  field note | sed 's/^/note: /'
} >> "$LOG"

if [ "$mode" = unchanged ]; then
  prior="$(field prior_status | head -1)"
  [ -n "$prior" ] || did_not_run "the head is unchanged since the last review, but its verdict was not saved"
  printf 'unchanged since the version last reviewed; its verdict carries over, no call made\n' >> "$LOG"
  finish "$prior"
fi
[ "$nparts" -gt 0 ] || did_not_run "the request came out empty"

# --- one agy call per part, in turn --------------------------------------------
k=0; rejects=""; failures=""; approvals=0
combined="$tmp/combined.txt"; : > "$combined"
usage_all="$tmp/usage.txt"; : > "$usage_all"
while IFS= read -r part; do
  k=$((k + 1))
  body="$tmp/out.$k.ndjson"; resp="$tmp/resp.$k.txt"; err="$tmp/err.$k.txt"
  ws="$tmp/ws.$k"; mkdir "$ws"
  # An empty directory of its own, never the repo: started in the repo, agy
  # tries to run the tests and the turn ends with no review (agy 1.3.3).
  rc=0
  ( cd "$ws" && "$BIN" --model "$MODEL" --print-timeout "$TIMEOUT" \
        --input-format stream-json --output-format stream-json \
        < "$part" > "$body" 2> "$err" ) || rc=$?
  parsed="$("$PY" "$here/gemini_sidecar.py" parse --stream "$body" --response "$resp" 2>>"$LOG")" \
    || parsed="status=UNPARSEABLE"
  status="$(printf '%s\n' "$parsed" | sed -n 's/^status=//p')"
  usage="$(printf '%s\n' "$parsed" | sed -n 's/^usage=//p')"
  printf '\n=== part %s/%s ===\n' "$k" "$nparts" >> "$LOG"
  [ -f "$resp" ] && sed -E 's/^([[:space:]]*)(VERDICT|GEMINI_)/| \1\2/' "$resp" >> "$LOG"
  printf '\nGEMINI_USAGE part %s/%s: %s\n' "$k" "$nparts" "${usage:-no usage event}" >> "$LOG"
  [ -n "$usage" ] && printf '%s\n' "$usage" >> "$usage_all"
  { printf '=== part %s/%s ===\n' "$k" "$nparts"; cat "$resp" 2>/dev/null; printf '\n'; } >> "$combined"

  if [ "$status" != SUCCESS ]; then
    why="agy status ${status:-<none>}, exit $rc"
    e="$(printf '%s\n' "$parsed" | sed -n 's/^error=//p')"
    [ -n "$e" ] || e="$(tr '\r\n' '  ' < "$err" | head -c 200)"
    [ -n "$e" ] && why="$why: $e"
    failures="${failures:+$failures; }part $k/$nparts: $why"
    continue
  fi
  verdict="$(grep -E '^[[:space:]]*VERDICT[[:space:]]*:' "$resp" | tail -1)"
  dec="$(printf '%s\n' "$verdict" | sed -E 's/^[[:space:]]*VERDICT[[:space:]]*:[[:space:]]*([A-Za-z]+).*/\1/' | tr '[:lower:]' '[:upper:]')"
  case "$dec" in
    APPROVE) approvals=$((approvals + 1)) ;;
    REJECT)
      reason="$(printf '%s\n' "$verdict" | sed -E 's/^[[:space:]]*VERDICT[[:space:]]*:[[:space:]]*[A-Za-z]+[[:space:]]*(--|—|-|:)?[[:space:]]*//' | tr -d '\r')"
      [ "$nparts" -gt 1 ] && reason="part $k/$nparts: $reason"
      rejects="${rejects:+$rejects; }${reason:-no reason given}" ;;
    *) failures="${failures:+$failures; }part $k/$nparts: Gemini returned no verdict" ;;
  esac
done < <(field part)

if [ -s "$usage_all" ]; then
  awk '{ for (i = 1; i <= NF; i++) { split($i, kv, "="); t[kv[1]] += kv[2]; if (!(kv[1] in seen)) { seen[kv[1]] = 1; order[++n] = kv[1] } } }
       END { printf "GEMINI_USAGE total:"; for (i = 1; i <= n; i++) printf " %s=%d", order[i], t[order[i]]; printf "\n" }' \
    "$usage_all" >> "$LOG"
fi

if [ -n "$rejects" ]; then
  final="REJECT -- $rejects"
elif [ -n "$failures" ]; then
  [ "$approvals" -gt 0 ] && failures="$failures (other parts approved)"
  did_not_run "$failures"
else
  final="APPROVE"
fi

# Remember this version only when every part was reviewed, so a failed or
# partial run is never the base of the next delta, and only under the key's lock.
if [ -z "$failures" ] && [ -n "$key_lock" ]; then
  "$PY" "$here/gemini_sidecar.py" save-state --state-dir "$sdir" --diff "$DIFF" \
    --response "$combined" --status "$final" --meta "$tmp/w/meta.json" 2>>"$LOG" \
    || printf 'note: could not save re-review state in %s\n' "$sdir" >> "$LOG"
fi
finish "$final"
