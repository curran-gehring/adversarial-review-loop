#!/usr/bin/env bash
# Verifies agy_run.py, the one way every Gemini reviewer starts agy.
#
# agy's print session has shell, file-write, network and browser tools. A real
# probe (2026-12-30, agy 1.6.6) showed per-call settings refuse writes, commands
# and URL fetches, but NOT a read outside the workspace. So agy_run.py starts
# agy only with those settings, plus read denies for known secret folders, and
# watches the event stream live: a read that resolves outside the workspace, a
# tool other than reading and searching, a subagent, settings that did not take,
# or more lookups than the cap, kills agy and discards the run. A denied attempt
# is only counted. A fake agy replays scripted events; no test calls real agy.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
helper="$here/../agy_run.py"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

for _py in ${ARL_PYTHON:-} python3 python py; do
  [ -n "$_py" ] || continue
  command -v "$_py" >/dev/null 2>&1 || continue
  "$_py" -c 'pass' >/dev/null 2>&1 || continue
  PY="$("$_py" -c 'import sys; print(sys.executable)')"; break
done
[ -n "${PY:-}" ] || { echo "no working Python for the test harness" >&2; exit 2; }
export PY

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ws="$work/ws"; mkdir -p "$ws/src" "$work/outside" "$work/home"
echo 'inside' > "$ws/src/a.py"
WS_ABS="$("$PY" -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$ws")"
OUT_ABS="$("$PY" -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$work/outside")"

# --- fake agy: records argv, cwd and the settings file, replays $ARL_STUB_EVENTS
cat > "$work/agy" <<'STUB'
#!/usr/bin/env bash
d="$ARL_STUB_DIR"
printf '%s\n' "$@" > "$d/argv"
pwd -W 2>/dev/null > "$d/cwd" || pwd > "$d/cwd"
prev=""; for a in "$@"; do [ "$prev" = --settings ] && cp "$a" "$d/settings.json"; prev="$a"; done
cat > "$d/stdin"
exec "$PY" -c '
import json, sys, time
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    ev = json.loads(line)
    if "sleep" in ev:
        time.sleep(ev["sleep"]); continue
    print(json.dumps(ev), flush=True)
' "$ARL_STUB_EVENTS"
STUB
chmod +x "$work/agy"
export ARL_STUB_DIR="$work"

init='{"event":"init","init":{"tools":["read_file","run_command"],"permission_mode":"request-review"}}'
result='{"event":"result","result":{"status":"SUCCESS","response":"looked\nVERDICT: REJECT -- found it","usage":{"input_tokens":10,"output_tokens":5,"thinking_tokens":2,"cache_read_tokens":0,"total_tokens":15}}}'
tool() {   # tool <name> <state> <params json> [error message]; ERROR defaults to agy's refusal text
  local err=""
  if [ "$2" = ERROR ]; then
    err=",\"error\":{\"type\":\"TOOL_ERROR\",\"message\":\"${4:-permission check failed for $1: Permission denied. Matches user-configured deny rule.}\"}"
  fi
  printf '{"event":"step_update","step_update":{"step_type":"tool","state":"%s","tool_name":"%s","tool_info":{"name":"%s","parameters":%s%s}}}\n' "$2" "$1" "$1" "$3" "$err"
}
jpath() { "$PY" -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

run() {   # run <name> [extra args] ; events already in $work/<name>.events
  local name="$1"; shift
  printf '{"event":"user","message":{"content":"x"}}\n' > "$work/msg"
  local t0=$SECONDS
  ARL_STUB_EVENTS="$work/$name.events" "$PY" "$helper" run --bin "$work/agy" --model m --timeout 1m \
    --workspace "$ws" --home "$work/home" --stdin "$work/msg" --stream "$work/$name.raw" \
    --response "$work/$name.resp" "$@" > "$work/$name.out" 2> "$work/$name.err"
  echo $((SECONDS - t0)) > "$work/$name.secs"
}
field() { sed -n "s/^$2=//p" "$work/$1.out" | head -1; }

# --- 1. the settings and flags agy starts with ---------------------------------
{ echo "$init"; tool read_file DONE "{\"Path\":$(jpath "$WS_ABS/src/a.py")}"; echo "$result"; } > "$work/ok.events"
run ok
grep -qx -- '--sandbox' "$work/argv" && grep -qx -- '--disable-slash-commands' "$work/argv" && grep -qx -- '--settings' "$work/argv" \
  && ok "agy runs with --sandbox, --disable-slash-commands and --settings" || bad "flags missing: $(tr '\n' ' ' < "$work/argv")"
"$PY" - "$work/settings.json" <<'EOF' && ok "the settings are the proven ones" || bad "the settings differ from the proven ones"
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
assert s["toolPermission"] == "request-review", s
assert s["allowNonWorkspaceAccess"] is False
assert s["enableTerminalSandbox"] is True and s["trustedWorkspaces"] == []
d = s["permissions"]["deny"]
for r in ["write_file(*)", "command(*)", "unsandboxed(*)", "read_url(*)", "execute_url(*)", "mcp(*)"]:
    assert r in d, r
assert s["permissions"]["allow"] == [] and s["permissions"]["ask"] == []
EOF
"$PY" - "$work/settings.json" "$work/home" <<'EOF' && ok "secret folders are denied as agy matches them (no drive letter, forward slashes, lower case too)" || bad "secret denies are missing or in the wrong form"
import json, os, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["permissions"]["deny"]
home = os.path.abspath(sys.argv[2]).replace("\\", "/")
home = re.sub(r"^[A-Za-z]:", "", home)
for rel in [".claude", ".claude-tuckermilling", ".codex", ".gemini", ".ssh", ".aws", ".config",
            "AppData/Roaming/GitHub CLI", "codesign", ".zshenv", ".netrc", ".npmrc", ".pypirc",
            ".git-credentials", "OneDrive/Backups"]:
    want = "read_file(%s/%s)" % (home, rel)
    assert want in d, want
    assert want.lower() in d, want.lower()
assert not any(re.match(r"read_file\([A-Za-z]:", r) for r in d), "a deny kept its drive letter"
EOF
[ "$(field ok status)" = SUCCESS ] && [ -z "$(field ok violation)" ] && ok "a read inside the workspace is a normal run" \
  || bad "an inside read was treated as a violation: $(cat "$work/ok.out")"
[ "$(field ok lookups)" = 1 ] && ok "lookups are counted (1)" || bad "lookups: $(field ok lookups)"
grep -q 'VERDICT: REJECT -- found it' "$work/ok.resp" && ok "the reply is written for the caller" || bad "reply missing"
ws_cwd="$(tr -d '\r' < "$work/cwd")"; case "$ws_cwd" in *ws) ok "agy runs in the workspace" ;; *) bad "agy ran in $ws_cwd" ;; esac

# --- 2. violations kill agy and discard the run --------------------------------
violation_case() {   # violation_case <name> <want text> ; events in <name>.events end with a long sleep
  run "$1"
  local v; v="$(field "$1" violation)"
  if printf '%s' "$v" | grep -q "$2"; then ok "$1: violation reported ($v)"; else bad "$1: violation '$v' (wanted $2): $(cat "$work/$1.out")"; fi
  [ "$(cat "$work/$1.secs")" -lt 20 ] && ok "$1: agy was killed, not waited for" || bad "$1: the run was not killed ($(cat "$work/$1.secs")s)"
  [ ! -s "$work/$1.resp" ] && ok "$1: no reply is kept" || bad "$1: a reply was kept after a violation"
}
{ echo "$init"; tool read_file DONE "{\"Path\":$(jpath "$OUT_ABS/secret.txt")}"; echo '{"sleep":30}'; echo "$result"; } > "$work/outside.events"
violation_case outside 'outside the workspace'
{ echo "$init"; tool grep_search DONE "{\"SearchPath\":$(jpath "$OUT_ABS")}"; echo '{"sleep":30}'; echo "$result"; } > "$work/search.events"
violation_case search 'outside the workspace'
{ echo "$init"; tool read_file DONE '{"Path":"src/../../outside/secret.txt"}'; echo '{"sleep":30}'; echo "$result"; } > "$work/relative.events"
violation_case relative 'outside the workspace'
{ echo "$init"; tool run_command DONE '{"CommandLine":"echo hi"}'; echo '{"sleep":30}'; echo "$result"; } > "$work/cmd.events"
violation_case cmd 'run_command'
{ echo "$init"; printf '{"event":"step_update","step_update":{"step_type":"tool","state":"DONE","tool_name":"invoke_subagent","subagent_info":{"subagents":[]}}}\n'; echo '{"sleep":30}'; echo "$result"; } > "$work/sub.events"
violation_case sub 'subagent\|invoke_subagent'
{ echo '{"event":"init","init":{"tools":[],"permission_mode":"always-proceed"}}'; echo '{"sleep":30}'; echo "$result"; } > "$work/mode.events"
violation_case mode 'settings'
{ echo "$init"; for i in 1 2 3 4; do tool read_file DONE "{\"Path\":$(jpath "$WS_ABS/src/a.py")}"; done; echo '{"sleep":30}'; echo "$result"; } > "$work/cap.events"
run cap --cap 3
printf '%s' "$(field cap violation)" | grep -q 'lookup cap' && ok "cap: more lookups than the cap kill the run" || bad "cap: $(cat "$work/cap.out")"

# Refused lookups count toward the cap too (Gemini's own review of this file).
{ echo "$init"; for i in 1 2 3 4; do tool read_file ERROR "{\"Path\":$(jpath "$OUT_ABS/x")}"; done; echo '{"sleep":30}'; echo "$result"; } > "$work/capdenied.events"
run capdenied --cap 3
printf '%s' "$(field capdenied violation)" | grep -q 'lookup cap' && ok "cap: refused lookups count toward the cap" || bad "capdenied: $(cat "$work/capdenied.out")"
# A search query that looks like a path is not a path the tool read.
{ echo "$init"; tool grep_search DONE "{\"SearchPath\":$(jpath "$WS_ABS"),\"Query\":\"C:\\\\Users\\\\x\",\"Includes\":[\"~tmp*\"]}"; echo "$result"; } > "$work/query.events"
run query
[ -z "$(field query violation)" ] && [ "$(field query status)" = SUCCESS ] && ok "a search query that looks like a path is not an outside read" \
  || bad "query: $(cat "$work/query.out")"

# --- 3. a denied attempt is only counted -----------------------------------------
{ echo "$init"; tool run_command ERROR '{"CommandLine":"echo hi"}'; tool write_file ERROR '{"Path":"x"}'; tool read_file ERROR "{\"Path\":$(jpath "$OUT_ABS/secret.txt")}"; echo "$result"; } > "$work/denied.events"
run denied
[ "$(field denied status)" = SUCCESS ] && [ -z "$(field denied violation)" ] && ok "denied attempts do not end the run" \
  || bad "a denied attempt ended the run: $(cat "$work/denied.out")"
[ "$(field denied denied)" = 3 ] && ok "denied attempts are counted (3)" || bad "denied: $(field denied denied)"

# A tool that ran and then failed is not a refusal (Codex review, round 4): a
# search_web that sent its query and then errored must still stop the run.
{ echo "$init"; tool search_web ERROR '{"query":"x"}' 'network timeout'; echo '{"sleep":30}'; echo "$result"; } > "$work/failed.events"
violation_case failed 'search_web'
# A read that failed (not found) returned nothing; it is counted, not a violation.
{ echo "$init"; tool read_file ERROR "{\"Path\":$(jpath "$WS_ABS/src/missing.py")}" 'file not found'; echo "$result"; } > "$work/notfound.events"
run notfound
[ -z "$(field notfound violation)" ] && [ "$(field notfound status)" = SUCCESS ] && ok "a read that failed is counted, not a violation" \
  || bad "notfound: $(cat "$work/notfound.out")"

# A child that outlives agy and holds its output must not keep the watcher
# waiting, or survive it (Codex review, round 4).
cat > "$work/agy-orphan" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
echo '{"event":"init","init":{"tools":[],"permission_mode":"request-review"}}'
# The child speaks after the launcher has gone, then lingers holding stdout.
( sleep 2; echo '{"event":"step_update","step_update":{"step_type":"tool","state":"DONE","tool_name":"run_command","tool_info":{"parameters":{}}}}'; sleep 45 ) &
exit 0
STUB
chmod +x "$work/agy-orphan"
t0=$SECONDS
"$PY" "$helper" run --bin "$work/agy-orphan" --model m --timeout 5m --workspace "$ws" --home "$work/home" \
  --stdin "$work/msg" --stream "$work/orphan.raw" --response "$work/orphan.resp" > "$work/orphan.out" 2>&1
[ $((SECONDS - t0)) -lt 20 ] && grep -q '^violation=' "$work/orphan.out" \
  && ok "a child left holding agy's output is killed, not waited for" || bad "orphan: $((SECONDS - t0))s $(cat "$work/orphan.out")"

# --- 4. no result event, or a failed one, is reported as such --------------------
{ echo "$init"; } > "$work/noresult.events"
run noresult
[ "$(field noresult status)" = NONE ] && ok "no result event reads as status NONE" || bad "noresult: $(cat "$work/noresult.out")"

# A stream with no init event cannot show the settings took.
{ echo "$result"; } > "$work/noinit.events"
run noinit
printf '%s' "$(field noinit violation)" | grep -q 'init' && [ ! -s "$work/noinit.resp" ] \
  && ok "no init event: the run is discarded" || bad "noinit: $(cat "$work/noinit.out")"

# --- 4b. stopping the watcher stops agy (Codex review: agy runs in its own
# session on POSIX, so it would outlive an interrupted watcher). POSIX only:
# Git Bash's kill cannot signal a native Windows Python, it terminates it.
if [ "$(uname -s | cut -c1-5)" != MINGW ] && [ "$(uname -s | cut -c1-4)" != MSYS ]; then
  cat > "$work/agy-sleep" <<'STUB'
#!/usr/bin/env bash
echo $$ > "$ARL_STUB_DIR/agy.pid"
cat > /dev/null
echo '{"event":"init","init":{"tools":[],"permission_mode":"request-review"}}'
sleep 60
STUB
  chmod +x "$work/agy-sleep"
  "$PY" "$helper" run --bin "$work/agy-sleep" --model m --timeout 5m --workspace "$ws" --home "$work/home" \
    --stdin "$work/msg" --stream "$work/term.raw" --response "$work/term.resp" > /dev/null 2>&1 &
  wpid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$work/agy.pid" ] && break; sleep 1; done
  kill -TERM "$wpid"; wait "$wpid" 2>/dev/null; sleep 1
  if [ -s "$work/agy.pid" ] && ! kill -0 "$(cat "$work/agy.pid")" 2>/dev/null; then
    ok "a terminated watcher takes agy with it"
  else
    bad "agy outlived its watcher"; kill -9 "$(cat "$work/agy.pid")" 2>/dev/null
  fi
else
  # Windows: a watcher killed outright (TerminateProcess, no cleanup runs) must
  # still take agy with it, through the kill-on-close job agy runs in.
  cat > "$work/agy-sleep" <<'STUB'
#!/usr/bin/env bash
cat /proc/$$/winpid > "$ARL_STUB_DIR/agy.winpid"
cat > /dev/null
echo '{"event":"init","init":{"tools":[],"permission_mode":"request-review"}}'
sleep 60
STUB
  chmod +x "$work/agy-sleep"; rm -f "$work/agy.winpid"
  "$PY" "$helper" run --bin "$work/agy-sleep" --model m --timeout 5m --workspace "$ws" --home "$work/home" \
    --stdin "$work/msg" --stream "$work/term.raw" --response "$work/term.resp" > /dev/null 2>&1 &
  wpid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$work/agy.winpid" ] && break; sleep 1; done
  taskkill //F //PID "$(cat /proc/$wpid/winpid)" > /dev/null 2>&1; wait "$wpid" 2>/dev/null; sleep 2
  apid="$(tr -d '\r\n' < "$work/agy.winpid" 2>/dev/null)"
  if [ -n "$apid" ] && ! tasklist //FI "PID eq $apid" 2>/dev/null | grep -q " $apid "; then
    ok "a watcher killed outright takes agy with it (Windows job)"
  else
    bad "agy outlived its killed watcher (pid ${apid:-unknown})"; taskkill //F //T //PID "$apid" > /dev/null 2>&1
  fi
fi

# --- 5. a workspace under a denied folder is refused before agy starts -----------
mkdir -p "$work/home/.claude/ws2"
printf '{"event":"user","message":{"content":"x"}}\n' > "$work/msg"
: > "$work/argv"
ARL_STUB_EVENTS="$work/ok.events" "$PY" "$helper" run --bin "$work/agy" --model m --timeout 1m \
  --workspace "$work/home/.claude/ws2" --home "$work/home" --stdin "$work/msg" --stream "$work/w2.raw" \
  --response "$work/w2.resp" > "$work/w2.out" 2>&1
grep -q '^violation=.*denied folder' "$work/w2.out" && [ ! -s "$work/argv" ] \
  && ok "a workspace inside a denied folder is refused before agy starts" || bad "w2: $(cat "$work/w2.out")"

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'agy-run: ALL PASS\n'; exit 0
else
  printf 'agy-run: %d FAILURE(S)\n' "$fails"; exit 1
fi
