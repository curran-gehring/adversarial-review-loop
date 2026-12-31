#!/usr/bin/env bash
# Mixed-panel adversarial review: run each lens on a DIFFERENT reviewer family.
#
# usage: panel-review.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# Same log contract as every other backend — <out_prefix>.{correctness,data,ui}.log,
# each ending in a VERDICT line, APPROVE iff all three APPROVE — so review-gate.sh
# and the pre-push hook consume it unchanged.
#
# WHY THIS EXISTS (measured, 2026-09-08 bake-off over 12 labeled diffs from real
# Rendition history): a single-model panel ships real bugs, because the three
# lenses share one model's blind spots.
#
#   gpt-5.6-luna       8/8 caught, 1/4 false-pos, 29m — MISSED the @ObservationIgnored
#                      subscription bug in a5ffe186 (rejected that diff for an
#                      unrelated purchase-stats complaint)
#   gemini-3.8-flash   7/8 caught, 0/4 false-pos,  8m — FOUND it, but MISSED the
#                      unreachable Non-food screen in db693146
#
# Each found a real shipped bug the other missed. Both bugs are in main today.
#
# CONFIG — ARL_PANEL, comma-separated "lens=backend:model":
#   ARL_PANEL="correctness=codex:gpt-5.6-luna,data=gemini:gemini-3.1-pro-high,ui=gemini:gemini-3.1-pro-high"
# Backends: codex (ChatGPT subscription, reads the repo), claude (Claude
# subscription), gemini (Antigravity CLI on the Google AI Pro/Ultra
# subscription), openrouter (metered; needs OPENROUTER_API_KEY, or ARL_PROXY_TOKEN
# behind the review proxy).
#
# The Gemini lenses run on the `gemini` backend (agy, Curran's Gemini
# subscription) and fall back to openrouter only when agy fails to produce a
# review -- see the fallback after the dispatch below (Curran, 2026-10-12).
#
# A lens absent from ARL_PANEL FAILS CLOSED. An unreviewed lens is a failed
# review, not a pass — the same rule the individual backends follow.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lenses.sh
. "$here/lenses.sh"          # for arl_abs / arl_clear_logs

DIFF="${1:?usage: panel-review.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-$PWD}"

# Absolute up front so the panel and its backends name the same files, whatever
# directory each ends up in — see arl_abs in lenses.sh.
DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"

# Claim the prefix before touching any log under it, so a second run cannot
# clear logs this one is still writing — see arl_lock_prefix in lenses.sh.
arl_lock_prefix "$OUT" || exit 2
dwork=""
trap '[ -n "$dwork" ] && rm -rf "$dwork"; arl_unlock_prefix' EXIT

# Clear every lens log FIRST — before the diff check, before spec validation,
# before anything at all that can exit. The check at the bottom asks only
# whether a VERDICT line exists, and each backend is launched with its output
# suppressed, so ANY early exit that leaves the previous run's log in place lets
# that run's `VERDICT: APPROVE` be read as this one's, passing a diff nobody
# reviewed. Backends clear the logs they own too, but only the panel can
# guarantee it, because only the panel sees whether a backend ran at all.
# The fix-then-rerun loop reuses one out-prefix by design, which is exactly when
# a stale approval is sitting there waiting to be inherited.
#
# This must stay the first executable statement after the arguments are read.
# Three separate review rounds found this same hole one line further up each
# time; putting it at the very top is what actually closes the class.
arl_clear_logs "$OUT" correctness data ui || exit 2
rm -f "$OUT".correctness.gemini.log "$OUT".data.gemini.log "$OUT".ui.gemini.log \
  "$OUT".correctness.gemini-fallback.log "$OUT".data.gemini-fallback.log "$OUT".ui.gemini-fallback.log \
  "$OUT".correctness.codex.log "$OUT".data.codex.log "$OUT".ui.codex.log \
  "$OUT".gemini-sidecar.log

DEFAULT_PANEL="correctness=codex:gpt-6.1-sol,data=codex:gpt-6.1-sol,ui=codex:gpt-6.1-sol"
PANEL="${ARL_PANEL:-$DEFAULT_PANEL}"

arl_require_diff "$DIFF" || exit 2

# Validate the whole spec BEFORE running anything, so a typo fails in a second
# rather than after one lens has already been paid for.
assigned=""
IFS=','
for entry in $PANEL; do
  unset IFS
  lens="${entry%%=*}"; rest="${entry#*=}"
  backend="${rest%%:*}"; model="${rest#*:}"
  case "$lens" in
    correctness|data|ui) ;;
    *) echo "panel-review: unknown lens '$lens' in ARL_PANEL" >&2; exit 2 ;;
  esac
  case "$backend" in
    codex|claude|openrouter|gemini) ;;
    *) echo "panel-review: unknown backend '$backend' for lens '$lens' (codex|claude|openrouter|gemini)" >&2; exit 2 ;;
  esac
  [ -n "$model" ] && [ "$model" != "$rest" ] \
    || { echo "panel-review: lens '$lens' has no model (expected backend:model)" >&2; exit 2; }
  if [ "$backend" = "openrouter" ] && [ -z "${OPENROUTER_API_KEY:-}${ARL_PROXY_TOKEN:-}" ]; then
    echo "panel-review: lens '$lens' uses openrouter but neither OPENROUTER_API_KEY nor ARL_PROXY_TOKEN is set" >&2; exit 2
  fi
  if [ "$backend" = "gemini" ] && ! command -v "${ARL_GEMINI_BIN:-agy}" >/dev/null 2>&1; then
    echo "panel-review: lens '$lens' uses gemini but '${ARL_GEMINI_BIN:-agy}' is not on PATH (winget install Google.AntigravityCLI)" >&2; exit 2
  fi
  case " $assigned " in
    *" $lens "*) echo "panel-review: lens '$lens' assigned twice" >&2; exit 2 ;;
  esac
  assigned="$assigned $lens"
  IFS=','
done
unset IFS

# The Gemini sidecar (gemini-sidecar.sh) runs beside the lenses: one agy call
# for the data and ui briefs, trimmed context, only for data-risk paths. On by
# default for the owners in ARL_GEMINI_SIDECAR_OWNERS; ARL_GEMINI_SIDECAR=0/1
# wins (arl_gemini_sidecar_decision in lenses.sh). When off, its log says why.
sidecar_why="$(arl_gemini_sidecar_decision "$REPO")" && sidecar_on=1 || sidecar_on=0

# --- delta re-reviews (review_delta.py), only with ARL_DELTA=1 -----------------
# A lens that reviewed an earlier version of this change (same ARL_REVIEW_KEY,
# or the caller's git branch) is sent only what changed since, its open
# findings and the pull request's file list, in a copy of repo_dir at the
# previous head. Every unsafe case is a full review, and the plan says why.
# ARL_REVIEW_FULL=1 makes this run full (and starts a new chain).
delta=0
if [ "${ARL_DELTA:-0}" = 1 ]; then
  dwork="$(mktemp -d)"
  if ! cp "$DIFF" "$dwork/full.diff"; then
    echo "delta review: off for this run -- could not copy the diff"
  else
    # One private copy from planning to saving, so what is saved is what was reviewed.
    DIFF="$dwork/full.diff"
    reviewers=""
    IFS=','
    for entry in $PANEL; do reviewers="$reviewers${reviewers:+,}$entry"; done
    unset IFS
    [ "$sidecar_on" = 1 ] && reviewers="$reviewers,sidecar=gemini:${ARL_GEMINI_MODEL:-gemini-4-neon-high}"
    force=""; [ "${ARL_REVIEW_FULL:-0}" = 1 ] && force="--force-full"
    # Every lens, full or delta, numbers its blocking findings, so a later
    # delta can answer each one by id.
    EXTRA="$EXTRA${EXTRA:+

}$ARL_DELTA_FINDING_RULE"
    DPY="$(arl_pick_python)" || DPY=""
    # The rules for the whole pull request, read once from the base, for the
    # delta lenses: their own diff names only the files changed since.
    if [ -n "$DPY" ] && EXTRA_RULES="$(arl_with_repo_rules "$EXTRA" "$DIFF" "$REPO")" \
      && ARL_LENS_CORRECTNESS="$ARL_LENS_CORRECTNESS" ARL_LENS_DATA="$ARL_LENS_DATA" ARL_LENS_UI="$ARL_LENS_UI" \
         ARL_LENS_RULES="$ARL_LENS_RULES" ARL_LENS_RULES_CLAUDE="${ARL_LENS_RULES_CLAUDE:-}" \
         ARL_DELTA_FINDING_RULE="$ARL_DELTA_FINDING_RULE" \
         "$DPY" "$here/review_delta.py" plan --key "${ARL_REVIEW_KEY:-}" --state "${ARL_DELTA_STATE:-$HOME/.arl-review-state}" \
           --diff "$DIFF" --repo "$REPO" --work "$dwork/d" --reviewers "$reviewers" $force > "$dwork/plan.out" 2> "$dwork/plan.err"; then
      delta=1
      cat "$dwork/plan.out"
    else
      echo "delta review: off for this run -- the planner failed: $(tr '\r\n' '  ' < "$dwork/plan.err" 2>/dev/null | head -c 300)"
    fi
  fi
fi

# delta_args <lens>: set D_DIFF, D_REPO, D_EXTRA and D_ENV for one lens: its
# delta inputs when the plan made it a DELTA, else the full review's.
delta_args() {
  D_DIFF="$DIFF"; D_REPO="$REPO"; D_EXTRA="$EXTRA"; D_ENV=(ARL_DELTA_LENS=full)
  if [ "$delta" = 1 ] && [ "$(cat "$dwork/d/$1.mode" 2>/dev/null)" = DELTA ]; then
    D_DIFF="$dwork/d/interdiff.diff"; D_REPO="$dwork/d/prevhead"
    D_EXTRA="$EXTRA_RULES

$(cat "$dwork/d/$1.brief")"
    D_ENV=(ARL_DELTA_LENS=delta "ARL_DELTA_PREFIX=$dwork/d/$1.prefix" "ARL_RULES_FILE=$dwork/d/no-rules.md")
  fi
}

if [ "$sidecar_on" = 1 ]; then
  delta_args sidecar
  # A delta's own diff may miss the data-risk paths the pull request touches;
  # the full diff decides whether the sidecar reviews at all.
  if [ "$D_DIFF" != "$DIFF" ]; then
    _arl_rules_match "${ARL_GEMINI_SIDECAR_PATHS:-$ARL_GEMINI_SIDECAR_PATHS_DEFAULT}" "$(arl_changed_paths "$DIFF")" \
      && D_ENV+=("ARL_GEMINI_SIDECAR_PATHS=*") || { D_DIFF="$DIFF"; D_REPO="$REPO"; D_EXTRA="$EXTRA"; D_ENV=(ARL_DELTA_LENS=full); }
  fi
  env "${D_ENV[@]}" "$here/gemini-sidecar.sh" "$D_DIFF" "$OUT" "$D_EXTRA" "$D_REPO" >/dev/null 2>&1 &
else
  printf 'GEMINI_SIDECAR: OFF -- %s\n' "${sidecar_why#off: }" > "$OUT.gemini-sidecar.log"
fi

# Launch each assigned lens on its own backend, all in parallel.
IFS=','
for entry in $PANEL; do
  unset IFS
  lens="${entry%%=*}"; rest="${entry#*=}"
  backend="${rest%%:*}"; model="${rest#*:}"
  case "$backend" in
    codex)      script="$here/fanout-review.sh";            var=ARL_CODEX_MODEL;      extra_env="ARL_FORCE_CODEX_FANOUT=1" ;;
    claude)     script="$here/claude-fanout-review.sh";     var=ARL_CLAUDE_MODEL;     extra_env="ARL_NOOP=1" ;;
    openrouter) script="$here/openrouter-fanout-review.sh"; var=ARL_OPENROUTER_MODEL; extra_env="ARL_NOOP=1" ;;
    gemini)     script="$here/gemini-fanout-review.sh";     var=ARL_GEMINI_MODEL;     extra_env="ARL_NOOP=1" ;;
  esac
  delta_args "$lens"
  env ARL_LENSES="$lens" "$extra_env" "$var=$model" "${D_ENV[@]}" \
    "$script" "$D_DIFF" "$OUT" "$D_EXTRA" "$D_REPO" >/dev/null 2>&1 &
  IFS=','
done
unset IFS
wait

# A sidecar delta must be one agy request (each part could confirm only its own
# findings). When it needs more, review in full instead, so an open sidecar
# finding is never dropped without a review.
if [ "$delta" = 1 ] && [ "$sidecar_on" = 1 ] && [ "$(cat "$dwork/d/sidecar.mode" 2>/dev/null)" = DELTA ] \
   && grep -q 'a delta re-review must fit one request' "$OUT.gemini-sidecar.log" 2>/dev/null; then
  why="its delta did not fit one request, so it reviewed in full"
  echo "delta review: sidecar: FULL -- $why"
  "$DPY" "$here/review_delta.py" demote --work "$dwork/d" --lens sidecar --reason "$why" \
    && "$here/gemini-sidecar.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO" >/dev/null 2>&1
fi

# agy infrastructure failures (not a REJECT the model actually wrote).
GEMINI_FAILED='^VERDICT: REJECT -- gemini [a-z]+ lens (failed to run|did not return a successful result|emitted no verdict|could not build its request)'

# A Gemini lens whose agy run failed (a quota, an outage, a retired model) retries once on agy
# at ARL_GEMINI_FALLBACK_MODEL: same subscription, so it is tried before metered
# OpenRouter. The first agy log is kept as <lens>.gemini.log.
# A different model from the default, so one model's quota or outage spares the retry.
gemini_fb="${ARL_GEMINI_FALLBACK_MODEL:-gemini-4-carbon-high}"
IFS=','
for entry in $PANEL; do
  unset IFS
  lens="${entry%%=*}"; rest="${entry#*=}"; backend="${rest%%:*}"; model="${rest#*:}"
  log="${OUT}.${lens}.log"
  if [ "$backend" = gemini ] && [ "$model" != "$gemini_fb" ] && grep -qE "$GEMINI_FAILED" "$log" 2>/dev/null; then
    mv "$log" "${OUT}.${lens}.gemini.log"
    env ARL_LENSES="$lens" ARL_NOOP=1 ARL_GEMINI_MODEL="$gemini_fb" \
      "$here/gemini-fanout-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO" >/dev/null 2>&1 &
  fi
  IFS=','
done
unset IFS
wait

# Subscription lenses run first; OpenRouter is the fallback.
# When agy fails to produce a review -- it errored, timed out, or gave no verdict --
# that lens reruns on OpenRouter, and the agy log is kept beside it as
# <lens>.gemini.log (or <lens>.gemini-fallback.log when the agy retry above
# already holds that name). Codex works the same way: a usage limit or crash leaves no
# VERDICT line, so the lens reruns on the same model over OpenRouter and the
# codex log is kept as <lens>.codex.log. A REJECT either one actually wrote is a
# review and stands. Without OPENROUTER_API_KEY or ARL_PROXY_TOKEN the failure
# stays and fails closed.
if [ -n "${OPENROUTER_API_KEY:-}${ARL_PROXY_TOKEN:-}" ]; then
  IFS=','
  for entry in $PANEL; do
    unset IFS
    lens="${entry%%=*}"; rest="${entry#*=}"; backend="${rest%%:*}"; model="${rest#*:}"
    log="${OUT}.${lens}.log"
    if [ "$backend" = codex ] && ! grep -qE '^[[:space:]]*VERDICT[[:space:]]*:' "$log" 2>/dev/null; then
      mv "$log" "${OUT}.${lens}.codex.log" 2>/dev/null
      env ARL_LENSES="$lens" ARL_NOOP=1 ARL_OPENROUTER_MODEL="openai/$model" \
        "$here/openrouter-fanout-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO" >/dev/null 2>&1 &
    fi
    if [ "$backend" = gemini ] && grep -qE "$GEMINI_FAILED" "$log" 2>/dev/null; then
      if [ -e "${OUT}.${lens}.gemini.log" ]; then
        mv "$log" "${OUT}.${lens}.gemini-fallback.log"
      else
        mv "$log" "${OUT}.${lens}.gemini.log"
      fi
      env ARL_LENSES="$lens" ARL_NOOP=1 ARL_OPENROUTER_MODEL="${ARL_OPENROUTER_MODEL:-google/gemini-3.8-flash}"         "$here/openrouter-fanout-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO" >/dev/null 2>&1 &
    fi
    IFS=','
  done
  unset IFS
  wait
fi

# Any lens the panel did not cover must fail closed.
for lens in correctness data ui; do
  log="${OUT}.${lens}.log"
  if ! grep -qE '^[[:space:]]*VERDICT[[:space:]]*:' "$log" 2>/dev/null; then
    printf 'VERDICT: REJECT -- panel produced no verdict for the %s lens\n' "$lens" >> "$log"
  fi
done

# Save each lens's review chain and check delta lenses confirmed their earlier
# findings fixed (review_delta.py record). If that cannot run, no delta lens's
# APPROVE can be checked, so each one is turned into a REJECT.
if [ "$delta" = 1 ]; then
  if ! "$DPY" "$here/review_delta.py" record --work "$dwork/d" --diff "$DIFF" --out "$OUT" 2> "$dwork/record.err"; then
    why="$(tr '\r\n' '  ' < "$dwork/record.err" | head -c 300)"
    echo "delta review: could not save the review state: $why"
    for lens in correctness data ui; do
      [ "$(cat "$dwork/d/$lens.mode" 2>/dev/null)" = DELTA ] \
        && printf 'VERDICT: REJECT -- delta re-review could not be recorded: %s\n' "$why" >> "${OUT}.${lens}.log"
    done
    [ "$(cat "$dwork/d/sidecar.mode" 2>/dev/null)" = DELTA ] \
      && printf 'GEMINI_SIDECAR: REJECT -- delta re-review could not be recorded\n' >> "$OUT.gemini-sidecar.log"
  fi
fi

# A REJECT the sidecar's Gemini wrote counts: it is added as the last verdict of
# the data and ui logs, the two briefs it reviewed. This runs after every lens
# fallback above, which look for a missing verdict and must not see this one.
# Anything else it reports (an approval, a skip, agy failing to run) adds no
# verdict line, so the normal panel's verdict stands and nothing falls back to
# metered OpenRouter.
if [ "$sidecar_on" = 1 ]; then
  sc="$(grep -E '^GEMINI_SIDECAR: ' "$OUT.gemini-sidecar.log" 2>/dev/null | tail -1)"
  case "$sc" in
    "GEMINI_SIDECAR: REJECT"*)
      reason="${sc#GEMINI_SIDECAR: REJECT}"; reason="${reason# -- }"
      for lens in data ui; do
        printf '\nVERDICT: REJECT -- gemini sidecar (data+ui): %s; findings in %s\n' \
          "${reason:-no reason given}" "$OUT.gemini-sidecar.log" >> "${OUT}.${lens}.log"
      done ;;
    "") sc="GEMINI_SIDECAR: DID-NOT-RUN -- Gemini reviewer did not run: it wrote no status line" ;;
  esac
  printf 'gemini sidecar: %s\n' "${sc#GEMINI_SIDECAR: }"
else
  printf 'gemini sidecar: OFF -- %s\n' "${sidecar_why#off: }"
fi

echo "FANOUT_DONE"
