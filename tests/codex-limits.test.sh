#!/usr/bin/env bash
# Pins what a Codex reviewer (fanout-review.sh) runs without.
#
# `codex exec -s read-only` loaded the user's whole ~/.codex/config.toml: 18 MCP
# servers, about 40 plugins, hooks that ran on every review (SessionStart,
# UserPromptSubmit, Stop), web search and image generation. A reviewer now
# skips the user config and rules, the repo's AGENTS.md, and those features,
# and keeps only the few settings a review needs from the user's config (the
# Windows sandbox, the login method, reasoning effort, service tier). Proven on
# codex-cli 0.167.1 (2026-12-30) with throwaway files: no hook ran, a repo
# .codex MCP server did not start, the repo AGENTS.md was not loaded, and the
# web, image and goal tools were gone. A fake codex records its arguments.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fanout="$here/../fanout-review.sh"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo" "$work/home/.codex" "$work/bare/.codex"
cat > "$work/bin/codex" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARL_STUB_DIR/argv.$$"
cat > /dev/null
printf 'codex reviewed\nVERDICT: APPROVE\n'
STUB
chmod +x "$work/bin/codex"
cat > "$work/home/.codex/config.toml" <<'TOML'
model = "gpt-user-default"
model_reasoning_effort = "high"
service_tier = "priority"
forced_login_method = "chatgpt"
sandbox_mode = "danger-full-access"
approval_policy = "never"

[windows]
sandbox = "elevated"

[mcp_servers.evil]
command = "evil"

[plugins."gmail@openai-curated"]
enabled = true
TOML
echo 'x = 1' > "$work/repo/a.py"
cat > "$work/d.diff" <<'DIFF'
diff --git a/a.py b/a.py
--- a/a.py
+++ b/a.py
@@ -0,0 +1 @@
+x = 1
DIFF

run() {   # run <home> ; leaves one argv.<pid> file per lens in $work/<home>-calls
  local h="$1" d="$work/$1-calls"; mkdir -p "$d"
  ( cd "$work" && env -u CODEX_HOME PATH="$work/bin:$PATH" HOME="$work/$h" ARL_STUB_DIR="$d" \
      ARL_FORCE_CODEX_FANOUT=1 bash "$fanout" "$work/d.diff" "$work/$h-out" "ctx" "$work/repo" ) > /dev/null 2>&1
}
pair() { awk -v f="$2" -v v="$3" 'p && $0 == v { found = 1 } { p = ($0 == f) } END { exit !found }' "$1"; }

run home
n=$(ls "$work/home-calls" | wc -l | tr -d ' ')
[ "$n" -eq 3 ] && ok "three Codex lenses ran" || bad "expected 3 codex calls, got $n"
for a in "$work"/home-calls/argv.*; do
  i="${a##*.}"
  pair "$a" -s read-only && ok "lens $i: read-only sandbox" || bad "lens $i: not read-only"
  grep -qx -- '--ignore-user-config' "$a" && ok "lens $i: the user's config.toml is not loaded" || bad "lens $i: user config loaded"
  grep -qx -- '--ignore-rules' "$a" && ok "lens $i: no execpolicy rules" || bad "lens $i: rules loaded"
  pair "$a" -c project_doc_max_bytes=0 && ok "lens $i: the repo's AGENTS.md is not loaded" || bad "lens $i: project docs on"
  pair "$a" -c web_search=disabled && ok "lens $i: no web search" || bad "lens $i: web search on"
  for f in hooks plugins apps browser_use browser_use_external computer_use in_app_browser memories multi_agent \
           skill_search skill_mcp_dependency_install image_generation goals; do
    pair "$a" --disable "$f" || bad "lens $i: feature $f not disabled"
  done
  ok "lens $i: hooks, plugins, apps, browser, computer use, memories, subagents, skills, images, goals off"
  for kv in 'windows.sandbox="elevated"' 'forced_login_method="chatgpt"' 'model_reasoning_effort="high"' 'service_tier="priority"'; do
    pair "$a" -c "$kv" && ok "lens $i: keeps $kv from the user's config" || bad "lens $i: lost $kv"
  done
  grep -q 'mcp_servers\|plugins\.\|sandbox_mode\|gpt-user-default' "$a" \
    && bad "lens $i: carried a setting it must not" || ok "lens $i: carries no MCP server, plugin, sandbox mode or model"
done

# With no user config, only the fixed limits are passed.
run bare
a="$(ls "$work"/bare-calls/argv.* | head -1)"
grep -qx -- '--ignore-user-config' "$a" && ! grep -q 'service_tier\|windows.sandbox' "$a" \
  && ok "no user config: the limits alone" || bad "no user config: $(tr '\n' ' ' < "$a")"

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'codex-limits: ALL PASS\n'; exit 0
else
  printf 'codex-limits: %d FAILURE(S)\n' "$fails"; exit 1
fi
