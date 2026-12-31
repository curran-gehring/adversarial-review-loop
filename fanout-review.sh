#!/usr/bin/env bash
# Model-aware parallel scoped adversarial review.
# usage: fanout-review.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# If the primary coder is Codex, dispatch Claude reviewers. If the primary coder
# is Claude (or unknown/legacy), dispatch Codex reviewers. Override with:
#   ARL_PRIMARY_MODEL=codex|claude
#
# Launches 3 tightly-scoped workers (correctness / data / ui) in parallel, each
# forbidden from exploring unrelated code, each ending with a VERDICT line.
# Writes one log per lens: <out_prefix>.{correctness,data,ui}.log
#
# Aggregate APPROVE iff all 3 say APPROVE. The caller does the aggregation:
#   grep -h '^VERDICT:' <out_prefix>.*.log
# (a single REJECT among the three means REJECT.)
#
# Requires the `codex` CLI (@openai/codex) on PATH, logged in.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lenses.sh
. "$here/lenses.sh"

detect_primary_model() {
  case "${ARL_PRIMARY_MODEL:-}" in
    codex|Codex|CODEX) echo "codex"; return ;;
    claude|Claude|CLAUDE) echo "claude"; return ;;
  esac

  if [ -n "${CODEX_SHELL:-}" ] || [ -n "${CODEX_THREAD_ID:-}" ] || [ -n "${CODEX_CI:-}" ]; then
    echo "codex"
    return
  fi

  echo "claude"
}

# An explicit backend choice wins over primary-coder detection. Use this to run
# the lenses on a model from neither the Claude nor the Codex family, so the
# three lenses stop sharing one model's blind spots.
if [ "${ARL_FANOUT_BACKEND:-}" = "openrouter" ]; then
  exec "$here/openrouter-fanout-review.sh" "$@"
fi
if [ "${ARL_FANOUT_BACKEND:-}" = "gemini" ]; then
  exec "$here/gemini-fanout-review.sh" "$@"
fi

if [ "${ARL_FORCE_CODEX_FANOUT:-}" != "1" ] && [ "$(detect_primary_model)" = "codex" ]; then
  exec "$here/claude-fanout-review.sh" "$@"
fi

DIFF="${1:?usage: fanout-review.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-$PWD}"   # default: current directory; pass the repo so codex can read source

# Absolute before the cd — see the rationale on arl_abs in lenses.sh.
DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"

# Which lenses this invocation runs. The panel runner sets this to a single
# lens so different lenses can run on different reviewer families; default is
# all three, so every existing caller is unaffected.
ARL_LENSES="${ARL_LENSES:-correctness data ui}"

# Claim the prefix before touching any log under it. A no-op when the panel
# launched us, since it already holds the lock — see arl_lock_prefix.
arl_lock_prefix "$OUT" || exit 1
trap 'arl_unlock_prefix' EXIT

# Clear them before anything below can exit, and stop if a stale verdict
# survives — see arl_clear_logs in lenses.sh.
arl_clear_logs "$OUT" $ARL_LENSES || exit 1

arl_require_diff "$DIFF" || exit 1

# The repo's review rules join the context before the cd, while a relative repo
# path still resolves — see arl_with_repo_rules in lenses.sh.
EXTRA="$(arl_with_repo_rules "$EXTRA" "$DIFF" "$REPO")" || exit 1

cd "$REPO" || { echo "fanout-review: cannot cd to repo: $REPO" >&2; exit 1; }

C="$ARL_LENS_CORRECTNESS"
D="$ARL_LENS_DATA"
U="$ARL_LENS_UI"
RULES="$ARL_LENS_RULES"

# A Codex reviewer runs without the user's config (Curran 2026-12-30): plain
# `codex exec` loaded ~/.codex/config.toml with its MCP servers, plugins and
# hooks (which ran on every review), plus web search and image tools. Proven
# on codex-cli 0.167.1 with throwaway files: with these flags no hook ran, a
# repo .codex MCP server did not start, the repo's AGENTS.md was not loaded,
# and the web, image and goal tools were gone. The read-only sandbox still lets
# a lens read files outside the repo, and the global AGENTS.md in CODEX_HOME
# still loads; see the README.
CODEX_LIMITS=(--ignore-user-config --ignore-rules -c project_doc_max_bytes=0 -c web_search=disabled)
for _f in hooks plugins apps browser_use browser_use_external computer_use in_app_browser memories \
          multi_agent skill_search skill_mcp_dependency_install image_generation goals; do
  CODEX_LIMITS+=(--disable "$_f")
done
# The few user settings a review still needs, read from the config it skips:
# the Windows sandbox the review relay depends on, the login method, the
# reasoning effort and the service tier. Simple scalar values only.
_codex_cfg="${CODEX_HOME:-${HOME:-}/.codex}/config.toml"
if [ -f "$_codex_cfg" ]; then
  while IFS= read -r _kv; do
    [ -n "$_kv" ] && CODEX_LIMITS+=(-c "$_kv")
  done < <(awk '
    /^[[:space:]]*\[/ { sect = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", sect); next }
    /^[[:space:]]*(#|$)/ { next }
    {
      line = $0; sub(/[[:space:]]+#.*$/, "", line)
      if (!match(line, /^[[:space:]]*[A-Za-z_]+[[:space:]]*=[[:space:]]*/)) next
      key = line; sub(/[[:space:]]*=.*$/, "", key); gsub(/[[:space:]]/, "", key)
      val = substr(line, RLENGTH + 1); sub(/[[:space:]]+$/, "", val)
      if (val !~ /^("[^"]*"|[A-Za-z0-9_.-]+)$/) next
      full = (sect == "" ? key : sect "." key)
      if (full == "windows.sandbox" || full == "forced_login_method" || full == "model_reasoning_effort" || full == "service_tier")
        print full "=" val
    }' "$_codex_cfg" | tr -d '\r')
fi

run() {
  local name="$1"; local lens="$2"
  arl_review_input "$DIFF" | codex exec -s read-only --skip-git-repo-check --model "${ARL_CODEX_MODEL:-gpt-6.1-sol}" "${CODEX_LIMITS[@]}" \
    "You are the ${name} lens of a parallel adversarial code review. ${lens} ${EXTRA} ${RULES}" \
    > "${OUT}.${name}.log" 2>&1
}

for _lens in $ARL_LENSES; do
  case "$_lens" in
    correctness) run correctness "$C" & ;;
    data)        run data        "$D" & ;;
    ui)          run ui          "$U" & ;;
    *) echo "unknown lens: $_lens" >&2; exit 2 ;;
  esac
done
wait

echo "FANOUT_DONE"
