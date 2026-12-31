#!/usr/bin/env bash
# Parallel scoped Claude adversarial review.
# usage: claude-fanout-review.sh <diff_path> <out_prefix> ["extra context"] [repo_dir]
#
# Launches 3 tightly-scoped Claude reviewers (correctness / data / ui) in
# parallel, each forbidden from exploring unrelated code, each ending with a
# VERDICT line. Same log contract as fanout-review.sh:
#   <out_prefix>.{correctness,data,ui}.log
#
# Requires the `claude` CLI on PATH, logged in to the Claude Code subscription,
# or a `claude setup-token` token in CLAUDE_REVIEW_OAUTH_TOKEN (environment or
# ~/.claude/secrets.env), which is then used for the reviewers only.
# Subscription-only invariant: never pass --bare, never set a metered key, and
# scrub ANTHROPIC_API_KEY from each reviewer subprocess even if the parent shell
# has one.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lenses.sh
. "$here/lenses.sh"

DIFF="${1:?usage: claude-fanout-review.sh <diff_path> <out_prefix> [\"extra context\"] [repo_dir]}"
OUT="${2:?missing <out_prefix>}"
EXTRA="${3:-}"
REPO="${4:-$PWD}"

# Absolute before the cd — see the rationale on arl_abs in lenses.sh. This
# backend pipes `cat "$DIFF"` into the reviewer, so a relative path that fails
# to open here sends an EMPTY diff to a model that can answer APPROVE.
DIFF="$(arl_abs "$DIFF")"
OUT="$(arl_abs "$OUT")"

# Which lenses this invocation runs. The panel runner sets this to a single
# lens so different lenses can run on different reviewer families; default is
# all three, so every existing caller is unaffected.
ARL_LENSES="${ARL_LENSES:-correctness data ui}"

# Claim the prefix before touching any log under it. A no-op when a parent
# runner already holds it — which is the case whenever the panel launched us, or
# when fanout-review.sh exec'd us. Standalone, this is the only lock taken.
arl_lock_prefix "$OUT" || exit 1
trap 'arl_unlock_prefix' EXIT

# Clear them before anything below can exit, and stop if a stale verdict
# survives — see arl_clear_logs in lenses.sh.
arl_clear_logs "$OUT" $ARL_LENSES || exit 1

arl_require_diff "$DIFF" || exit 1

# The repo's review rules join the context before the cd, while a relative repo
# path still resolves — see arl_with_repo_rules in lenses.sh.
EXTRA="$(arl_with_repo_rules "$EXTRA" "$DIFF" "$REPO")" || exit 1

cd "$REPO" || { echo "claude-fanout-review: cannot cd to repo: $REPO" >&2; exit 1; }

CLAUDE_MODEL="${ARL_CLAUDE_MODEL:-claude-fable-5}"
CLAUDE_TIMEOUT="${ARL_CLAUDE_TIMEOUT:-600}"

# A long-lived `claude setup-token` token for the reviewer alone, so a review
# does not depend on whichever interactive login the machine has. Read only
# this one line from the secrets file; sourcing it would hand every other secret
# to the reviewer. It reaches only the reviewer subprocess below: a global
# CLAUDE_CODE_OAUTH_TOKEN would move every Claude Code session onto it. With no
# token anywhere the reviewer keeps its own login, as before.
REVIEW_TOKEN="${CLAUDE_REVIEW_OAUTH_TOKEN:-}"
if [ -z "$REVIEW_TOKEN" ] && [ -r "$HOME/.claude/secrets.env" ]; then
  REVIEW_TOKEN="$(grep -E '^[[:space:]]*(export[[:space:]]+)?CLAUDE_REVIEW_OAUTH_TOKEN=' "$HOME/.claude/secrets.env" \
    | tail -n 1 | sed -E 's/^[^=]*=//' | tr -d '\r')"
  REVIEW_TOKEN="${REVIEW_TOKEN#[\"\']}"
  REVIEW_TOKEN="${REVIEW_TOKEN%[\"\']}"
fi

# A reviewer may read and search the repo copy it runs in, nothing else (Curran
# 2026-12-30). Plain `claude -p` ran with the user's settings: bypassPermissions,
# allow rules for Read, Glob, Grep and Bash anywhere, hooks, plugins and MCP
# servers. Proven on Claude Code 2.1.358 with throwaway files: with these flags
# the session had only Glob, Grep and Read and no MCP server; reads, searches
# and listings outside the folder were refused (dontAsk); Bash and Write did
# not exist; a hostile repo's .claude/settings.json, .mcp.json and CLAUDE.md
# were ignored. --setting-sources "" loads neither the user's nor the repo's
# settings. Never --bare: it ignores the subscription login.
CLAUDE_LIMITS=(--tools "Read,Grep,Glob" --strict-mcp-config --permission-mode dontAsk
  --setting-sources "" --settings '{"disableAllHooks": true}' --disable-slash-commands)

C="$ARL_LENS_CORRECTNESS"
D="$ARL_LENS_DATA"
U="$ARL_LENS_UI"
# Claude reviewers also get the notes-block rule; see ARL_LENS_RULES_CLAUDE in lenses.sh.
RULES="$ARL_LENS_RULES $ARL_LENS_RULES_CLAUDE"

run() {
  local name="$1" lens="$2" rc=0 tmo=""
  if command -v timeout >/dev/null 2>&1; then tmo="timeout"
  elif command -v gtimeout >/dev/null 2>&1; then tmo="gtimeout"; fi

  {
    printf 'You are the %s lens of a parallel adversarial code review.\n\n' "$name"
    printf '%s\n\n' "$lens"
    [ -n "$EXTRA" ] && printf 'Extra context: %s\n\n' "$EXTRA"
    printf '%s\n\nUnified diff:\n' "$RULES"
    arl_review_input "$DIFF"
  } | {
    # This side of the pipe is a subshell, so the export stays here; it is
    # not passed as an argument, which would show the token in a process list.
    [ -n "$REVIEW_TOKEN" ] && export CLAUDE_CODE_OAUTH_TOKEN="$REVIEW_TOKEN"
    if [ -n "$tmo" ]; then
      env -u ANTHROPIC_API_KEY -u CLAUDE_REVIEW_OAUTH_TOKEN "$tmo" "$CLAUDE_TIMEOUT" claude -p --model "$CLAUDE_MODEL" "${CLAUDE_LIMITS[@]}"
    else
      env -u ANTHROPIC_API_KEY -u CLAUDE_REVIEW_OAUTH_TOKEN claude -p --model "$CLAUDE_MODEL" "${CLAUDE_LIMITS[@]}"
    fi
  } > "${OUT}.${name}.log" 2>&1
  rc=$?

  if [ "$rc" -ne 0 ]; then
    printf 'VERDICT: REJECT -- claude reviewer unavailable for %s lens (exit %s)\n' "$name" "$rc" >> "${OUT}.${name}.log"
  elif ! grep -qE '^[[:space:]]*VERDICT[[:space:]]*:' "${OUT}.${name}.log" 2>/dev/null; then
    printf 'VERDICT: REJECT -- claude reviewer emitted no verdict for %s lens\n' "$name" >> "${OUT}.${name}.log"
  fi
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
