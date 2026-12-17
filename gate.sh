#!/bin/sh
# The review gate's entry point: pick a panel, pick a runner, hand off.
# usage: gate.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# This logic used to live only in an untracked ~/fanout-review.sh on the
# mac-mini, which meant Windows had no gate at all and the two hosts could not
# be brought into line even in principle. It is version-controlled here so both
# machines run the same gate; the ONLY per-host difference is the default
# repo_dir, supplied as ARL_DEFAULT_REPO by a thin shim.
#
# DEFAULT GATE = MIXED PANEL (switched 2026-09-08, from the 12-case bake-off over
# real Rendition history). One model on all three lenses ships real bugs, because
# the lenses share that model's blind spots:
#   gpt-5.6-luna      8/8 caught, 1/4 false-pos, 29m — MISSED the @ObservationIgnored
#                     subscription bug (rejected that diff for an unrelated reason)
#   gemini-3.8-flash  7/8 caught, 0/4 false-pos,  8m — found it, but MISSED the
#                     unreachable Non-food screen
# Each caught a real shipped bug the other missed. The panel runs both families.
#
# Correctness uses the opposite author family on its subscription. Data and UI
# use Gemini 4 Neon High on Curran's personal Gemini account through agy
# (Curran 2026-11-30, after agy dropped Gemini 4 Argon and 3.8 Flash). A failed
# Neon lens retries on agy Gemini 4 Carbon High, then on OpenRouter Gemini; see
# panel-review.sh.
#
# Personal repos are the exception: codex on all three lenses (Curran
# 2026-12-17); see the default_panel block below.
set -u

here="$(cd "$(dirname "$0")" && pwd)"

DIFF="${1:?usage: gate.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-${ARL_DEFAULT_REPO:-$PWD}}"

export ARL_CODEX_MODEL="${ARL_CODEX_MODEL:-gpt-6.1-sol}"  # Curran 2026-11-10 (was gpt-5.6-luna)
export ARL_CLAUDE_MODEL="${ARL_CLAUDE_MODEL:-sonnet}"  # alias = latest Sonnet
export ARL_OPENROUTER_MODEL="${ARL_OPENROUTER_MODEL:-google/gemini-3.8-flash}"
export ARL_GEMINI_MODEL="${ARL_GEMINI_MODEL:-gemini-4-neon-high}"

# Match the single-model runner's author detection, with explicit author first.
case "${ARL_PRIMARY_MODEL:-}" in
  codex|Codex|CODEX) primary=codex ;;
  claude|Claude|CLAUDE) primary=claude ;;
  *)
    if [ -n "${CODEX_SHELL:-}" ] || [ -n "${CODEX_THREAD_ID:-}" ] || [ -n "${CODEX_CI:-}" ]; then
      primary=codex
    else
      primary=claude
    fi ;;
esac
if [ "$primary" = codex ]; then
  correctness="claude:$ARL_CLAUDE_MODEL"
else
  correctness="codex:$ARL_CODEX_MODEL"
fi
# Model overrides now affect the panel too, so escalation cannot silently stay
# on the routine model. An explicit panel remains the highest-priority choice.
# Whether the caller chose a panel, read before the default below fills it in.
_arl_panel_given="${ARL_PANEL:+1}"
default_panel="correctness=$correctness,data=gemini:$ARL_GEMINI_MODEL,ui=gemini:$ARL_GEMINI_MODEL"

# Personal repos (origin owned by curran-gehring) are reviewed by codex on all
# three lenses (Curran 2026-12-17); the org's repos keep the mixed panel. A git
# archive extract has no origin, so its caller names the owner in ARL_REPO_OWNER.
# A codex author keeps the mixed panel: codex reviewing codex is the blind spot.
repo_owner() {
  if [ -n "${ARL_REPO_OWNER:-}" ]; then printf '%s' "$ARL_REPO_OWNER"; return; fi
  url="$(git -C "$REPO" remote get-url origin 2>/dev/null)" || return 0
  printf '%s' "$url" | sed -E 's#^.*github\.com[:/]+##; s#/.*$##'
}
if [ "$primary" = claude ] && [ "$(repo_owner)" = curran-gehring ]; then
  default_panel="correctness=codex:$ARL_CODEX_MODEL,data=codex:$ARL_CODEX_MODEL,ui=codex:$ARL_CODEX_MODEL"
fi
export ARL_PANEL="${ARL_PANEL:-$default_panel}"


# Escape hatches, all preserving the same log/VERDICT contract:
#   ARL_GATE=single  -> all three lenses on ONE model, chosen to be a different
#                       family from whoever is writing the code: fanout-review.sh
#                       sends a Claude author to codex and a codex author to
#                       Claude. It is not "always codex" — that would hand the
#                       review to the same family that wrote the diff, which is
#                       the single-model blind spot the panel exists to avoid.
#                       Set ARL_FORCE_CODEX_FANOUT=1 to pin codex regardless.
#   ARL_GATE=nocodex -> codex-free panel (see below)
#   ARL_PANEL=...    -> reassign lenses, e.g. escalate one to x-ai/grok-4.6
# Use ARL_GATE=single if OpenRouter is down or unfunded — the panel FAILS CLOSED
# on a missing key rather than silently degrading to a weaker review.

# ARL_GATE=nocodex -> codex-free panel, for when the ChatGPT subscription is out
# of usage. The correctness lens moves to the SAME model (gpt-6.1-sol) over
# OpenRouter, so the panel keeps its two-family structure and the bake-off
# numbers above still describe it. Two differences worth knowing:
#   - it costs money on all three lenses (gpt-6.1-sol is $2/$10 per Mtok on
#     OpenRouter, about ten times luna, so expect roughly $0.30-1/run), and
#   - the HTTP backend cannot browse the repo, so correctness sees the diff plus
#     the current contents of every file the diff touches, not the whole tree.
# openai/gpt-6.1-sol must stay on the proxy worker's ALLOWED_MODELS or this
# fails closed with a 400 (adversarial-review-loop/openrouter-proxy).
# ~/.arl-nocodex is a machine-wide switch for the same thing: agents already
# running pick it up on their next gate run, which an env var cannot reach.
# An explicit ARL_GATE or ARL_PANEL wins, and an unset HOME (set -u) skips it.
if [ -n "${HOME:-}" ] && [ -e "$HOME/.arl-nocodex" ] && [ -z "${ARL_GATE:-}" ] && [ -z "$_arl_panel_given" ]; then
  ARL_GATE=nocodex
fi
if [ "${ARL_GATE:-panel}" = "nocodex" ]; then
  export ARL_PANEL="correctness=openrouter:openai/gpt-6.1-sol,data=openrouter:google/gemini-3.8-flash,ui=openrouter:google/gemini-3.8-flash"
  exec "$here/panel-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO"
fi

if [ "${ARL_GATE:-panel}" = "single" ]; then
  exec "$here/fanout-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO"
fi

exec "$here/panel-review.sh" "$DIFF" "$OUT" "$EXTRA" "$REPO"
