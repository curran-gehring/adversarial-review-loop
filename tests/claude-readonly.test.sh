#!/usr/bin/env bash
# Pins the limits every Claude reviewer runs under (claude-fanout-review.sh).
#
# Plain `claude -p` in the repo ran with the user's settings: bypassPermissions,
# allow rules for Read, Glob, Grep and Bash anywhere, hooks, plugins and MCP
# servers. A reviewer may read and search the repo copy it was given, nothing
# else. Proven on Claude Code 2.1.358 (2026-12-30) with throwaway files: with
# these flags the session had only Glob, Grep and Read and no MCP server; reads,
# searches and listings outside the folder were refused (dontAsk); Bash and
# Write did not exist; and a hostile repo's .claude/settings.json (allow
# everything, bypassPermissions, a SessionStart hook), .mcp.json and CLAUDE.md
# were all ignored. A fake claude records its arguments; no test calls Claude.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../claude-fanout-review.sh"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo" "$work/home"
cat > "$work/bin/claude" <<'STUB'
#!/usr/bin/env bash
d="$ARL_STUB_DIR"; n=$$   # the lenses run in parallel: one file each
printf '%s\n' "$@" > "$d/argv.$n"
pwd > "$d/cwd.$n"
cat > /dev/null
printf 'checked\nVERDICT: APPROVE\n'
STUB
chmod +x "$work/bin/claude"
echo 'x = 1' > "$work/repo/a.py"
cat > "$work/d.diff" <<'DIFF'
diff --git a/a.py b/a.py
--- a/a.py
+++ b/a.py
@@ -0,0 +1 @@
+x = 1
DIFF

( cd "$work" && env PATH="$work/bin:$PATH" HOME="$work/home" ARL_STUB_DIR="$work" \
    bash "$script" "$work/d.diff" "$work/out" "ctx" "$work/repo" ) > "$work/run.out" 2>&1

n=$(ls "$work" | grep -c '^argv\.')
[ "$n" -eq 3 ] && ok "three Claude lenses ran" || bad "expected 3 claude calls, got $n: $(cat "$work/run.out")"

# The argument that follows a flag, from one recorded argv (one per line).
after() { awk -v f="$2" 'p { print; exit } $0 == f { p = 1 }' "$1"; }
for a in "$work"/argv.*; do
  i="${a##*.}"
  [ "$(after "$a" --tools)" = "Read,Grep,Glob" ] && ok "lens $i: only Read, Grep and Glob" || bad "lens $i: --tools is '$(after "$a" --tools)'"
  grep -qx -- '--strict-mcp-config' "$a" && ok "lens $i: no MCP servers" || bad "lens $i: MCP servers allowed"
  grep -qx -- '--mcp-config' "$a" && bad "lens $i: an MCP config was passed" || ok "lens $i: no MCP config passed"
  [ "$(after "$a" --permission-mode)" = dontAsk ] && ok "lens $i: dontAsk, so anything outside the repo is refused" \
    || bad "lens $i: permission mode '$(after "$a" --permission-mode)'"
  if grep -qx -- '--setting-sources' "$a" && [ -z "$(after "$a" --setting-sources)" ]; then
    ok "lens $i: no user or project settings (their allow rules, hooks, plugins, CLAUDE.md)"
  else
    bad "lens $i: settings sources '$(after "$a" --setting-sources)'"
  fi
  printf '%s' "$(after "$a" --settings)" | grep -q '"disableAllHooks": *true' && ok "lens $i: hooks off" || bad "lens $i: hooks not disabled"
  grep -qx -- '--disable-slash-commands' "$a" && ok "lens $i: no skills or slash commands" || bad "lens $i: slash commands on"
  grep -qxE -- '--bare|--dangerously-skip-permissions|--allow-dangerously-skip-permissions' "$a" \
    && bad "lens $i: a forbidden flag was passed" || ok "lens $i: no --bare, no permission bypass"
  case "$(cat "$work/cwd.$i")" in */repo) ok "lens $i: runs in the repo copy" ;; *) bad "lens $i: ran in $(cat "$work/cwd.$i")" ;; esac
done

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'claude-readonly: ALL PASS\n'; exit 0
else
  printf 'claude-readonly: %d FAILURE(S)\n' "$fails"; exit 1
fi
