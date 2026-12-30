#!/usr/bin/env bash
# Low-usage Gemini reviewer: the data and ui briefs in ONE agy call.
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
#   - it runs only when the diff touches a data-risk path.
# Every run is a full review of the exact diff it is given; nothing is saved
# between runs. panel-review.sh runs it beside the normal panel when
# ARL_GEMINI_SIDECAR=1 or the repo's owner is in ARL_GEMINI_SIDECAR_OWNERS
# (empty by default; see arl_gemini_sidecar_decision in lenses.sh).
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
CAP=15   # lookups a review may make; gemini_sidecar.py's prompt states the same

DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"
REPO="$(arl_abs "$REPO")"
case "$BIN" in */*|*\\*) BIN="$(arl_abs "$BIN")" ;; esac
LOG="$OUT.gemini-sidecar.log"

arl_lock_prefix "$OUT" || exit 2
tmp=""
trap '[ -n "$tmp" ] && rm -rf "$tmp"; arl_unlock_prefix' EXIT
: > "$LOG" 2>/dev/null || { echo "gemini-sidecar: cannot write $LOG" >&2; exit 2; }

finish() {
  printf 'GEMINI_SIDECAR: %s\n' "$1" >> "$LOG"
  printf 'gemini sidecar: %s\n' "$1"
  exit 0
}
did_not_run() { finish "DID-NOT-RUN -- Gemini reviewer did not run: $1"; }

arl_require_diff "$DIFF" 2>>"$LOG" || did_not_run "the diff is missing or holds no patch"
# Everything below reads one private copy, so the gate and the request see the
# same bytes even if the caller's file is rewritten meanwhile.
tmp="$(mktemp -d)"; chmod 700 "$tmp"
cp "$DIFF" "$tmp/review.diff" 2>>"$LOG" || did_not_run "could not copy the diff"
DIFF="$tmp/review.diff"
arl_require_diff "$DIFF" 2>>"$LOG" || did_not_run "the diff changed into one that holds no patch"
paths="$(arl_changed_paths "$DIFF" 2>>"$LOG")" || did_not_run "could not read the paths the diff touches"
pats="${ARL_GEMINI_SIDECAR_PATHS:-$ARL_GEMINI_SIDECAR_PATHS_DEFAULT}"
_arl_rules_match "$pats" "$paths" \
  || finish "SKIPPED -- Gemini reviewer skipped: the diff touches no data-risk path (ARL_GEMINI_SIDECAR_PATHS)"

BIN_PATH="$(command -v "$BIN" 2>/dev/null)" || did_not_run "'$BIN' is not on PATH"
PY="$(arl_pick_python)" || did_not_run "no working Python (set ARL_PYTHON)"
case "$MAX_BYTES" in ''|*[!0-9]*) did_not_run "ARL_GEMINI_SIDECAR_MAX_BYTES is not a whole number" ;; esac
REPO_RULES="$(arl_with_repo_rules "" "$DIFF" "$REPO" 2>>"$LOG")" \
  || did_not_run "the repository review rules could not be read"

ARL_LENS_DATA="$ARL_LENS_DATA" ARL_LENS_UI="$ARL_LENS_UI" ARL_EXTRA="$EXTRA" ARL_REPO_RULES="$REPO_RULES" \
ARL_RULES="$ARL_LENS_RULES" \
  "$PY" "$here/gemini_sidecar.py" prepare --diff "$DIFF" --repo "$REPO" --work "$tmp/w" \
    --max-bytes "$MAX_BYTES" --workspace "$tmp/ws" 2>>"$LOG" \
  || did_not_run "could not build the request"

plan="$tmp/w/plan.env"
field() { sed -n "s/^$1=//p" "$plan"; }
nparts="$(field part | wc -l | tr -d ' ')"
{
  printf 'gemini sidecar: model %s, full review, repo_dir holds the %s of the change, %s request(s)\n' \
    "$MODEL" "$(field orientation | head -1)" "$nparts"
  field workspace_note | sed 's/^/workspace: /'
  field note | sed 's/^/note: /'
} >> "$LOG"

[ "$nparts" -gt 0 ] || did_not_run "the request came out empty"

# --- one agy call per part, in turn --------------------------------------------
k=0; rejects=""; failures=""; approvals=0; stopped=""
usage_all="$tmp/usage.txt"; : > "$usage_all"
while IFS= read -r part; do
  k=$((k + 1))
  body="$tmp/out.$k.ndjson"; resp="$tmp/resp.$k.txt"; err="$tmp/err.$k.txt"
  # agy_run.py starts agy confined (the settings proven on agy 1.6.6) in the
  # curated copy, and kills it on a read outside the copy, any tool beyond
  # reading and searching, or more lookups than the cap. Its status lines,
  # not agy's exit code, decide: agy can exit 0 on a turn that failed.
  parsed="$("$PY" "$here/agy_run.py" run --bin "$BIN_PATH" --model "$MODEL" --timeout "$TIMEOUT" \
      --workspace "$tmp/ws" --home "${HOME:-}" --stdin "$part" --stream "$body" --response "$resp" \
      --cap "$CAP" 2> "$err")" || parsed="status=UNPARSEABLE"
  status="$(printf '%s\n' "$parsed" | sed -n 's/^status=//p')"
  usage="$(printf '%s\n' "$parsed" | sed -n 's/^usage=//p')"
  rc="$(printf '%s\n' "$parsed" | sed -n 's/^exit=//p')"
  violation="$(printf '%s\n' "$parsed" | sed -n 's/^violation=//p')"
  printf '\n=== part %s/%s ===\n' "$k" "$nparts" >> "$LOG"
  [ -f "$resp" ] && sed -E 's/^([[:space:]]*)(VERDICT|GEMINI_)/| \1\2/' "$resp" >> "$LOG"
  printf '\nGEMINI_USAGE part %s/%s: %s\n' "$k" "$nparts" "${usage:-no usage event}" >> "$LOG"
  dt="$(printf '%s\n' "$parsed" | sed -n 's/^denied_tools=//p')"
  printf 'GEMINI_LOOKUPS part %s/%s: used=%s denied=%s cap=%s%s\n' "$k" "$nparts" \
    "$(printf '%s\n' "$parsed" | sed -n 's/^lookups=//p')" "$(printf '%s\n' "$parsed" | sed -n 's/^denied=//p')" \
    "$CAP" "${dt:+ (refused: $dt)}" >> "$LOG"
  [ -n "$usage" ] && printf '%s\n' "$usage" >> "$usage_all"

  if [ -n "$violation" ]; then
    printf 'GEMINI_SIDECAR_ALERT: agy was stopped and its review discarded: %s\n' "$violation" >> "$LOG"
    printf 'gemini-sidecar: ALERT: %s\n' "$violation" >&2
    stopped="${stopped:+$stopped; }part $k/$nparts: $violation"
    continue
  fi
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

# A part the watcher stopped is no review: its verdict was discarded above. A
# REJECT from a part that finished cleanly still counts (each part is its own
# agy session); with none, the stopped part means the reviewer did not run.
if [ -n "$rejects" ]; then
  final="REJECT -- $rejects"
  [ -n "$stopped" ] && printf 'note: a REJECT from a clean part stands although agy was stopped in: %s\n' "$stopped" >> "$LOG"
elif [ -n "$stopped" ]; then
  did_not_run "agy was stopped: $stopped"
elif [ -n "$failures" ]; then
  [ "$approvals" -gt 0 ] && failures="$failures (other parts approved)"
  did_not_run "$failures"
else
  final="APPROVE"
fi

finish "$final"
