#!/usr/bin/env bash
# Verifies the opt-in Gemini sidecar reviewer (gemini-sidecar.sh) and how the
# panel uses it (ARL_GEMINI_SIDECAR=1).
#
# The sidecar exists to make a Gemini review cheap enough to run on agy's small
# quota: one call for the data and ui briefs, trimmed context, and only for
# diffs that touch data-risk paths. Two rules matter
# for the gate itself and are pinned here:
#   - a REJECT Gemini wrote counts toward the panel's verdict, and
#   - agy failing to run (quota, outage, no result event) is NOT a REJECT; the
#     normal panel's verdict stands, and nothing falls back to metered OpenRouter.
# A fake agy stands in for the real one; these tests never spend quota.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
sidecar="$here/../gemini-sidecar.sh"
panel="$here/../panel-review.sh"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

for _py in ${ARL_PYTHON:-} python3 python py; do
  [ -n "$_py" ] || continue
  command -v "$_py" >/dev/null 2>&1 || continue
  "$_py" -c 'pass' >/dev/null 2>&1 || continue
  ARL_STUB_PY="$_py"; break
done
[ -n "${ARL_STUB_PY:-}" ] || { echo "no working Python for the test harness" >&2; exit 2; }
export ARL_STUB_PY

stubdir="$(mktemp -d)"; work="$(mktemp -d)"
trap 'rm -rf "$stubdir" "$work"' EXIT

# --- fake agy -----------------------------------------------------------------
# Saves each call's stdin to calls/<n>.in and argv to calls/argv, then emits a
# usage event and a result event the way agy 1.6 does in stream-json mode.
cat > "$stubdir/agy" <<'STUB'
#!/usr/bin/env bash
d="$ARL_STUB_CALLS"; mkdir -p "$d"
n=$(( $(ls "$d" | grep -c '\.in$') + 1 ))
cat > "$d/$n.in"
printf '%s\n' "$*" >> "$d/argv"
# The files agy can see: its working folder, the curated copy.
find . -type f | sed 's#^\./##' | sort > "$d/$n.files"
cp db/001_init.sql "$d/$n.001" 2>/dev/null
case "${ARL_STUB_MODE:-ok}" in
  noresult) echo 'Error: quota exhausted for model' >&2; exit "${ARL_STUB_RC:-1}" ;;
esac
ARL_STUB_N="$n" ARL_R="${ARL_STUB_RESPONSE:-checked the data and ui briefs\nVERDICT: APPROVE}" \
ARL_S="${ARL_STUB_STATUS:-SUCCESS}" "$ARL_STUB_PY" -c '
import json, os
if os.environ.get("ARL_STUB_INIT", "1") == "1":
    print(json.dumps({"event": "init", "init": {"tools": ["read_file"], "permission_mode": "request-review"}}))
if os.environ.get("ARL_STUB_TOOL_STEP") and os.environ.get("ARL_STUB_TOOL_CALL", os.environ["ARL_STUB_N"]) == os.environ["ARL_STUB_N"]:
    print(json.dumps({"event": "step_update", "step_update": {"step_type": "tool", "state": "DONE",
        "tool_name": os.environ["ARL_STUB_TOOL_STEP"],
        "tool_info": {"parameters": {"Path": os.environ.get("ARL_STUB_TOOL_PATH", "db/001_init.sql")}}}}), flush=True)
print(json.dumps({"event": "step_update", "step_update": {"state": "DONE",
    "usage": {"input_tokens": 1000, "output_tokens": 300, "thinking_tokens": 200,
              "cache_read_tokens": 0, "total_tokens": 1300}}}))
print(json.dumps({"event": "result", "result": {"status": os.environ["ARL_S"],
    "response": os.environ["ARL_R"].replace("\\n", "\n")}}))
'
exit "${ARL_STUB_RC:-0}"
STUB
cat > "$stubdir/codex" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
printf 'codex reviewed\nVERDICT: APPROVE\n'
STUB
chmod +x "$stubdir/agy" "$stubdir/codex"
export PATH="$stubdir:$PATH"
unset ARL_GEMINI_SIDECAR ARL_GEMINI_SIDECAR_PATHS ARL_GEMINI_SIDECAR_MAX_BYTES

calls() { ls "$ARL_STUB_CALLS" 2>/dev/null | grep -c '\.in$'; }
# Every prompt sent so far, decoded from its NDJSON message.
allin() {
  for f in "$ARL_STUB_CALLS"/*.in; do
    [ -f "$f" ] && "$ARL_STUB_PY" -c '
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    if l.strip():
        sys.stdout.buffer.write(json.loads(l)["message"]["content"].encode("utf-8") + b"\n")
' "$f"
  done
}
status_line() { grep -E '^GEMINI_SIDECAR: ' "$1.gemini-sidecar.log" 2>/dev/null | tail -1; }
newcalls() { export ARL_STUB_CALLS="$work/calls-$1"; rm -rf "$ARL_STUB_CALLS"; }

# --- fixture repo at the BASE of the change -----------------------------------
repo="$work/repo"; mkdir -p "$repo/db" "$repo/src"
printf 'CREATE TABLE a (id int);\n' > "$repo/db/001_init.sql"
printf 'CREATE TABLE b (id int);\n' > "$repo/db/002_more.sql"
printf '<template><div/></template>\n' > "$repo/src/App.vue"

cat > "$work/v1.diff" <<'DIFF'
diff --git a/db/001_init.sql b/db/001_init.sql
--- a/db/001_init.sql
+++ b/db/001_init.sql
@@ -1 +1,2 @@
 CREATE TABLE a (id int);
+ALTER TABLE a ADD COLUMN UNCHANGED_HUNK_MARKER int;
diff --git a/db/002_more.sql b/db/002_more.sql
--- a/db/002_more.sql
+++ b/db/002_more.sql
@@ -1 +1,2 @@
 CREATE TABLE b (id int);
+ALTER TABLE b ADD COLUMN FIRST_VERSION_MARKER int;
DIFF
cat > "$work/ui.diff" <<'DIFF'
diff --git a/src/App.vue b/src/App.vue
--- a/src/App.vue
+++ b/src/App.vue
@@ -1 +1 @@
-<template><div/></template>
+<template><span/></template>
DIFF

run_sidecar() {   # run_sidecar <out> <diff> [env...]
  local out="$1" diff="$2"; shift 2
  ( cd "$work" && env "$@" bash "$sidecar" "$diff" "$out" "test context" "$repo" ) > "$out.stdout" 2>&1
}

# --- 1. path gating -----------------------------------------------------------
newcalls gate-ui; out="$work/gate-ui"
run_sidecar "$out" "$work/ui.diff"
[ "$(calls)" -eq 0 ] && ok "a diff with no data-risk paths makes no agy call" \
  || bad "a ui-only diff called agy $(calls) time(s)"
status_line "$out" | grep -q 'SKIPPED' && ok "a skipped review says so in one log line" \
  || bad "no SKIPPED line: $(status_line "$out")"

newcalls gate-ovr; out="$work/gate-ovr"
run_sidecar "$out" "$work/ui.diff" ARL_GEMINI_SIDECAR_PATHS='*.vue'
[ "$(calls)" -eq 1 ] && ok "ARL_GEMINI_SIDECAR_PATHS overrides the default patterns" \
  || bad "override did not run the review ($(calls) calls)"

# --- 2. one call covers the data and ui briefs, files sent once --------------
newcalls one; out="$work/one"
run_sidecar "$out" "$work/v1.diff"
[ "$(calls)" -eq 1 ] && ok "one agy call for both briefs" || bad "expected 1 agy call, got $(calls)"
allin | grep -q 'Review ONLY data & persistence' && allin | grep -q 'Review ONLY UI/view-layer' \
  && ok "the call carries both the data and the ui brief" || bad "a brief is missing from the prompt"
allin | grep -q 'Review ONLY correctness' \
  && bad "the correctness brief leaked into the sidecar" || ok "the correctness brief is not sent"
[ "$(allin | grep -o 'FIRST_VERSION_MARKER' | wc -l | tr -d ' ')" -le 2 ] \
  && ok "each change travels once in the diff (plus once in its context)" \
  || bad "a change was sent more than twice"
status_line "$out" | grep -q '^GEMINI_SIDECAR: APPROVE' && ok "an approval is recorded" \
  || bad "no APPROVE status: $(status_line "$out")"
grep -q -- '--input-format stream-json' "$ARL_STUB_CALLS/argv" \
  && ok "the prompt goes on stdin as stream-json" || bad "not stream-json"
grep -q 'UNCHANGED_HUNK_MARKER' "$ARL_STUB_CALLS/argv" \
  && bad "the prompt leaked onto argv" || ok "the prompt stays off argv"

# --- 3. usage of every call is logged -----------------------------------------
grep -qE '^GEMINI_USAGE part 1/1: input_tokens=1000 output_tokens=300 thinking_tokens=200 cache_read_tokens=0 total_tokens=1300' \
  "$out.gemini-sidecar.log" && ok "the call's usage event is logged" \
  || bad "usage not logged: $(grep GEMINI_USAGE "$out.gemini-sidecar.log")"
grep -qE '^GEMINI_USAGE total: input_tokens=1000 .*total_tokens=1300' "$out.gemini-sidecar.log" \
  && ok "a usage total is logged" || bad "no usage total"

# --- 4. a prompt over the byte cap splits by file, sharing nothing extra ------
newcalls split; out="$work/split"
run_sidecar "$out" "$work/v1.diff" ARL_GEMINI_SIDECAR_MAX_BYTES=1
[ "$(calls)" -eq 2 ] && ok "a prompt over the cap splits into one call per file group" \
  || bad "expected 2 calls when split, got $(calls)"
a=$(grep -l 'UNCHANGED_HUNK_MARKER' "$ARL_STUB_CALLS"/*.in | wc -l | tr -d ' ')
b=$(grep -l 'FIRST_VERSION_MARKER' "$ARL_STUB_CALLS"/*.in | wc -l | tr -d ' ')
[ "$a" -eq 1 ] && [ "$b" -eq 1 ] && ok "each file goes to exactly one part" \
  || bad "a file went to $a and $b parts"
grep -c 'Review ONLY UI/view-layer' "$ARL_STUB_CALLS"/*.in | grep -q ':0$' \
  && bad "a part lost the briefs" || ok "every part carries the briefs"
grep -qE '^GEMINI_USAGE total: input_tokens=2000 ' "$out.gemini-sidecar.log" \
  && ok "usage totals add up across parts" || bad "split usage total wrong"

# --- 5. a REJECT Gemini wrote is recorded with its reason ---------------------
newcalls rej; out="$work/rej"
run_sidecar "$out" "$work/v1.diff" ARL_STUB_RESPONSE='[data] column lost\nVERDICT: REJECT -- migration drops rows'
status_line "$out" | grep -q '^GEMINI_SIDECAR: REJECT -- migration drops rows' \
  && ok "a Gemini REJECT is recorded with its reason" || bad "REJECT not recorded: $(status_line "$out")"

# --- 6. agy failing is "did not run", never a REJECT --------------------------
for case in "noresult|ARL_STUB_MODE=noresult" "status|ARL_STUB_STATUS=ERROR" \
            "noverdict|ARL_STUB_RESPONSE=no verdict here" "missingbin|ARL_GEMINI_BIN=agy-not-installed"; do
  name="${case%%|*}"; envset="${case#*|}"
  newcalls "fail-$name"; out="$work/fail-$name"
  run_sidecar "$out" "$work/v1.diff" "$envset"
  st="$(status_line "$out")"
  if printf '%s' "$st" | grep -q '^GEMINI_SIDECAR: DID-NOT-RUN -- Gemini reviewer did not run: .'; then
    ok "$name: reported as 'Gemini reviewer did not run: <reason>'"
  else
    bad "$name: wrong status: $st"
  fi
  grep -qE '^GEMINI_SIDECAR: REJECT' "$out.gemini-sidecar.log" \
    && bad "$name: an agy failure became a REJECT" || ok "$name: no REJECT recorded"
done
# agy's exit code is not the signal: a SUCCESS result with a verdict is a review.
newcalls rcsuccess; out="$work/rcsuccess"
run_sidecar "$out" "$work/v1.diff" ARL_STUB_RC=1
status_line "$out" | grep -q '^GEMINI_SIDECAR: APPROVE' \
  && ok "a SUCCESS result counts even when agy exits non-zero" \
  || bad "trusted \$? over .result.status: $(status_line "$out")"

# --- 6b. Gemini reads a curated copy, never the repo's agy config -------------
# It may read and search the repository, at the change's current version, but
# agy must never load the repo's .agents (hooks, MCP, plugins), .gemini or rule
# files, and secrets and bulk stay out.
cur="$work/curated-src"; cp -r "$repo" "$cur"
mkdir -p "$cur/.agents" "$cur/.gemini" "$cur/sub"
echo '{}' > "$cur/.agents/hooks.json"; echo x > "$cur/.gemini/settings.json"
echo rules > "$cur/GEMINI.md"; echo rules > "$cur/sub/AGENTS.md"; echo '{}' > "$cur/.mcp.json"
echo 'TOKEN=1' > "$cur/.env"; echo 'TOKEN=2' > "$cur/sub/.env.local"
head -c 1100000 /dev/zero > "$cur/big.bin"
# Windows and macOS file systems ignore case, so agy would load these too.
mkdir -p "$cur/up/.Agents" "$cur/up/.GEMINI"; echo '{}' > "$cur/up/.Agents/hooks.json"; echo x > "$cur/up/.GEMINI/s.json"
echo rules > "$cur/up/Gemini.md"; echo 'T=3' > "$cur/up/.ENV"; echo '{}' > "$cur/up/.MCP.json"
newcalls curate; out="$work/curate"
( cd "$work" && bash "$sidecar" "$work/v1.diff" "$out" "ctx" "$cur" ) > /dev/null 2>&1
files="$ARL_STUB_CALLS/1.files"
grep -qx 'db/001_init.sql' "$files" && grep -qx 'src/App.vue' "$files" \
  && ok "the copy holds the repository's files" || bad "the copy is missing files: $(tr '\n' ' ' < "$files" 2>/dev/null)"
grep -q 'UNCHANGED_HUNK_MARKER' "$ARL_STUB_CALLS/1.001" 2>/dev/null \
  && ok "the copy holds the current version of a changed file" || bad "the copy holds the base version"
for gone in .agents/hooks.json .gemini/settings.json GEMINI.md sub/AGENTS.md .mcp.json .env sub/.env.local big.bin \
            up/.Agents/hooks.json up/.GEMINI/s.json up/Gemini.md up/.ENV up/.MCP.json; do
  grep -qx "$gone" "$files" && bad "the copy kept $gone" || ok "the copy leaves out $gone"
done
grep -q '^workspace: curated copy' "$out.gemini-sidecar.log" && grep -q 'left out:.*\.agents' "$out.gemini-sidecar.log" \
  && ok "the log says it is a curated copy and what it left out" || bad "no curated-copy line: $(grep -i workspace "$out.gemini-sidecar.log")"
# The copy is the current version: the diff applied to a base checkout.
gitcur="$work/curated-git"; cp -r "$repo" "$gitcur"; git -C "$gitcur" init -q; git -C "$gitcur" -c core.autocrlf=false add -A
echo 'not tracked' > "$gitcur/untracked.txt"
newcalls curate-git; out="$work/curate-git"
( cd "$work" && bash "$sidecar" "$work/v1.diff" "$out" "ctx" "$gitcur" ) > /dev/null 2>&1
grep -qx 'untracked.txt' "$ARL_STUB_CALLS/1.files" && bad "a git checkout's untracked file was copied" \
  || ok "a git checkout gives only its tracked files"
grep -qx '.git/HEAD' "$ARL_STUB_CALLS/1.files" && bad "the copy holds .git" || ok "the copy leaves out .git"
grep -q -- '--sandbox' "$ARL_STUB_CALLS/argv" && ok "the sidecar starts agy confined" || bad "the sidecar started agy unconfined"
allin | grep -q 'read and search' && ok "the prompt says Gemini may read and search the repository" \
  || bad "the prompt does not offer the repository"

# --- 6c. the watcher's verdict: a run it stopped is not a review ----------------
newcalls watch; out="$work/watch"
run_sidecar "$out" "$work/v1.diff" ARL_STUB_TOOL_STEP=read_file ARL_STUB_TOOL_PATH="$work/outside-secret.txt" \
  ARL_STUB_RESPONSE='[data] bad\nVERDICT: REJECT -- injected'
st="$(status_line "$out")"
printf '%s' "$st" | grep -q '^GEMINI_SIDECAR: DID-NOT-RUN -- Gemini reviewer did not run: .*outside the workspace' \
  && ok "an outside read: Gemini reviewer did not run" || bad "outside read: $st"
grep -q '^GEMINI_SIDECAR_ALERT: ' "$out.gemini-sidecar.log" && ok "the outside read is logged loudly" || bad "no alert line"
grep -q '^GEMINI_SIDECAR: REJECT' "$out.gemini-sidecar.log" && bad "the stopped run's REJECT was kept" || ok "the stopped run's verdict is discarded"
# A split review whose second part was stopped still counts the first part's
# REJECT: that part was its own clean session (Codex review, round 2).
newcalls watchsplit; out="$work/watchsplit"
run_sidecar "$out" "$work/v1.diff" ARL_GEMINI_SIDECAR_MAX_BYTES=1 ARL_STUB_TOOL_STEP=read_file ARL_STUB_TOOL_CALL=2 \
  ARL_STUB_TOOL_PATH="$work/outside-secret.txt" ARL_STUB_RESPONSE='[data] real\nVERDICT: REJECT -- column lost'
st="$(status_line "$out")"
printf '%s' "$st" | grep -q '^GEMINI_SIDECAR: REJECT -- part 1/2: column lost' \
  && ok "a clean part's REJECT stands when another part was stopped" || bad "split stop: $st"
grep -q '^GEMINI_SIDECAR_ALERT: ' "$out.gemini-sidecar.log" && ok "and the stopped part is still logged loudly" || bad "no alert for the stopped part"
grep -c 'column lost' "$out.gemini-sidecar.log" | grep -q '^[12]$' && ! grep -q 'part 2/2: column lost' "$out.gemini-sidecar.log" \
  && ok "the stopped part's own verdict is not counted" || bad "the stopped part's verdict was counted"

newcalls lookups; out="$work/lookups"
run_sidecar "$out" "$work/v1.diff" ARL_STUB_TOOL_STEP=read_file ARL_STUB_TOOL_PATH=db/001_init.sql
grep -qE '^GEMINI_LOOKUPS part 1/1: used=1 denied=0 cap=15' "$out.gemini-sidecar.log" \
  && ok "lookups are logged with the cap" || bad "lookups: $(grep LOOKUPS "$out.gemini-sidecar.log")"
status_line "$out" | grep -q '^GEMINI_SIDECAR: APPROVE' && ok "a read inside the copy is a normal review" \
  || bad "an inside read was refused: $(status_line "$out")"

# --- 7. the repo may be checked out at the head instead of the base ----------
headrepo="$work/headrepo"; cp -r "$repo" "$headrepo"
( cd "$headrepo" && git apply "$work/v1.diff" )
newcalls headrepo; out="$work/headrepo-out"
( cd "$work" && bash "$sidecar" "$work/v1.diff" "$out" "ctx" "$headrepo" ) > /dev/null 2>&1
allin | grep -qE '^ *2 \| ALTER TABLE b ADD COLUMN FIRST_VERSION_MARKER' \
  && ok "a head checkout still shows the current version, line-numbered" \
  || bad "head checkout context wrong"
newcalls baserepo; out="$work/baserepo-out"
run_sidecar "$out" "$work/v1.diff"
allin | grep -qE '^ *2 \| ALTER TABLE b ADD COLUMN FIRST_VERSION_MARKER' \
  && ok "a base checkout shows the current version, with the diff applied" \
  || bad "base checkout context is not the current version"

# --- 8. every run is a full review; nothing is kept between runs ----------------
# Delta re-reviews and carried verdicts are left for a later release; this one
# must not read or write any state, whatever the environment says.
newcalls nostate
run_sidecar "$work/ns1" "$work/v1.diff" HOME="$work/home" XDG_CACHE_HOME= ARL_REVIEW_KEY='repo#1'
run_sidecar "$work/ns2" "$work/v1.diff" HOME="$work/home" XDG_CACHE_HOME= ARL_REVIEW_KEY='repo#1'
[ "$(calls)" -eq 2 ] && [ "$(allin | grep -c 'UNCHANGED_HUNK_MARKER')" -ge 2 ] \
  && ok "the same diff twice gets two full reviews" || bad "a second run was not a full review ($(calls) calls)"
[ ! -e "$work/home/.cache" ] && ok "nothing is written to a cache" || bad "the sidecar wrote state under HOME"

# --- 9. panel integration --------------------------------------------------------
codex_panel="correctness=codex:gpt-6.1-sol,data=codex:gpt-6.1-sol,ui=codex:gpt-6.1-sol"
last_verdict() { grep -E '^[[:space:]]*VERDICT[[:space:]]*:' "$1" 2>/dev/null | tail -1; }

newcalls p0; out="$work/p0"
ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > /dev/null 2>&1
[ "$(calls)" -eq 0 ] && ok "a repo_dir that is not a git checkout gets no Gemini call by default" \
  || bad "the default panel called agy for an unknown owner"
grep -q '^GEMINI_SIDECAR: OFF -- .*owner' "$out.gemini-sidecar.log" 2>/dev/null \
  && ok "the log says the sidecar is off because the owner is unknown" \
  || bad "no reason logged for an unknown owner: $(cat "$out.gemini-sidecar.log" 2>/dev/null)"

newcalls p1; out="$work/p1"
ARL_GEMINI_SIDECAR=1 ARL_STUB_RESPONSE='[data] rows lost\nVERDICT: REJECT -- rows lost' \
  ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > "$out.stdout" 2>&1
[ "$(calls)" -eq 1 ] && ok "ARL_GEMINI_SIDECAR=1 adds one Gemini call to the panel" \
  || bad "sidecar panel made $(calls) agy calls"
for lens in data ui; do
  last_verdict "$out.$lens.log" | grep -q '^VERDICT: REJECT -- gemini sidecar' \
    && ok "a Gemini REJECT counts toward the $lens verdict" \
    || bad "$lens verdict ignores the Gemini REJECT: $(last_verdict "$out.$lens.log")"
done
last_verdict "$out.correctness.log" | grep -q '^VERDICT: APPROVE' \
  && ok "the correctness verdict is left alone" || bad "correctness verdict changed"

newcalls p2; out="$work/p2"
ARL_GEMINI_SIDECAR=1 ARL_STUB_MODE=noresult \
  ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > "$out.stdout" 2>&1
for lens in correctness data ui; do
  last_verdict "$out.$lens.log" | grep -q '^VERDICT: APPROVE' \
    && ok "agy failing leaves the $lens verdict standing" \
    || bad "agy failing changed the $lens verdict: $(last_verdict "$out.$lens.log")"
done
grep -q 'Gemini reviewer did not run' "$out.stdout" \
  && ok "the panel reports that the Gemini reviewer did not run" || bad "panel did not report the failure"

newcalls p3; out="$work/p3"
ARL_GEMINI_SIDECAR=1 ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > /dev/null 2>&1
grep -c '^VERDICT' "$out.data.log" | grep -q '^1$' \
  && ok "a Gemini APPROVE adds no verdict line" || bad "a Gemini APPROVE was appended"

# --- 9b. on by default for personal repos, off for the org --------------------
# Owner of origin: curran-gehring is personal; tuckermilling (and anything else)
# is not. ARL_GEMINI_SIDECAR=0/1 always wins; an owner that cannot be read is off.
# The owner checks name the owners list; by default it is empty (next block).
decide() { ( cd "$work" && env ARL_GEMINI_SIDECAR_OWNERS=curran-gehring "$@" bash -c '. "$1/lenses.sh"; arl_gemini_sidecar_decision "$2"' _ "$here/.." "$repo_arg" ); }
mkrepo() {   # mkrepo <dir> <origin url or "">
  rm -rf "$1"; cp -r "$repo" "$1"; git -C "$1" init -q
  [ -n "$2" ] && git -C "$1" remote add origin "$2"
}
mkrepo "$work/personal" "git@github.com:curran-gehring/FirstWord.git"
mkrepo "$work/org" "git@github.com:tuckermilling/tucker_bi.git"
mkrepo "$work/noorigin" ""
for case in \
  "on|git@github.com:curran-gehring/FirstWord.git" \
  "on|https://github.com/Curran-Gehring/FirstWord.git" \
  "on|ssh://git@github.com/curran-gehring/FirstWord" \
  "on|https://token@github.com/curran-gehring/FirstWord/" \
  "off|git@github.com:tuckermilling/tucker_bi.git" \
  "off|https://github.com/tuckermilling/tucker_bi" \
  "off|C:/Dev/FirstWord" \
  "off|/c/Dev/FirstWord" \
  "off|../FirstWord"; do
  want="${case%%|*}"; url="${case#*|}"
  git -C "$work/noorigin" remote remove origin 2>/dev/null
  git -C "$work/noorigin" remote add origin "$url"
  repo_arg="$work/noorigin"; got="$(decide)"; rc=$?
  if { [ "$want" = on ] && [ "$rc" -eq 0 ]; } || { [ "$want" = off ] && [ "$rc" -ne 0 ]; }; then
    ok "origin $url -> $want"
  else
    bad "origin $url should be $want, got: $got"
  fi
done
git -C "$work/noorigin" remote remove origin
repo_arg="$work/noorigin"; decide >/dev/null && bad "no origin turned it on" || ok "no origin -> off"
repo_arg="$work/personal"; decide ARL_GEMINI_SIDECAR=0 >/dev/null && bad "ARL_GEMINI_SIDECAR=0 lost to a personal owner" \
  || ok "ARL_GEMINI_SIDECAR=0 wins over a personal owner"
repo_arg="$work/org"; decide ARL_GEMINI_SIDECAR=1 >/dev/null && ok "ARL_GEMINI_SIDECAR=1 wins over the org" \
  || bad "ARL_GEMINI_SIDECAR=1 lost to the org"
repo_arg="$repo"; decide ARL_REPO_OWNER=curran-gehring >/dev/null && ok "ARL_REPO_OWNER names a personal owner for an archive" \
  || bad "ARL_REPO_OWNER=curran-gehring was ignored"
repo_arg="$work/personal"; decide ARL_REPO_OWNER=tuckermilling >/dev/null && bad "ARL_REPO_OWNER=tuckermilling lost to origin" \
  || ok "ARL_REPO_OWNER wins over origin"
repo_arg="$work/personal"; decide ARL_GEMINI_SIDECAR=yes >/dev/null && bad "ARL_GEMINI_SIDECAR=yes turned it on" \
  || ok "a value other than 0 or 1 is off"
# A folder inside someone else's checkout (a review extract under a personal
# config repo, say) must not borrow that checkout's owner.
mkdir -p "$work/personal/extract"; cp -r "$repo/db" "$work/personal/extract/"
repo_arg="$work/personal/extract"; got="$(decide)" && bad "a folder inside a personal checkout borrowed its owner" \
  || ok "a folder inside another checkout is off: $got"
rm -rf "$work/personal/extract"

# On by default for personal repos (Curran 2026-12-30, "now with new limits"),
# off for the org's.
newcalls dp; out="$work/dp"
ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$work/personal" > "$out.stdout" 2>&1
[ "$(calls)" -eq 1 ] && ok "a personal repo gets the sidecar by default" \
  || bad "a personal repo made $(calls) agy calls by default"
newcalls dpe; out="$work/dpe"
ARL_GEMINI_SIDECAR_OWNERS= ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$work/personal" > /dev/null 2>&1
grep -q '^GEMINI_SIDECAR: OFF -- .*ARL_GEMINI_SIDECAR_OWNERS' "$out.gemini-sidecar.log" 2>/dev/null \
  && ok "an empty owners list turns it off, and the log says so" || bad "empty owners: $(cat "$out.gemini-sidecar.log" 2>/dev/null)"
newcalls do; out="$work/do"
ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$work/org" > "$out.stdout" 2>&1
[ "$(calls)" -eq 0 ] && ok "an org repo gets no sidecar by default" || bad "an org repo called agy by default"
grep -q '^GEMINI_SIDECAR: OFF -- .*tuckermilling' "$out.gemini-sidecar.log" 2>/dev/null \
  && ok "the log names the org owner as the reason" || bad "no org reason: $(cat "$out.gemini-sidecar.log" 2>/dev/null)"
grep -q 'gemini sidecar: OFF' "$out.stdout" && ok "the panel prints that the sidecar is off" || bad "panel did not print the off reason"
newcalls do1; out="$work/do1"
ARL_GEMINI_SIDECAR=1 ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$work/org" > /dev/null 2>&1
[ "$(calls)" -eq 1 ] && ok "ARL_GEMINI_SIDECAR=1 turns it on for an org repo" || bad "=1 did not run on an org repo"
newcalls dp0; out="$work/dp0"
ARL_GEMINI_SIDECAR=0 ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$work/personal" > /dev/null 2>&1
[ "$(calls)" -eq 0 ] && ok "ARL_GEMINI_SIDECAR=0 turns it off for a personal repo" || bad "=0 still ran on a personal repo"

# A stale sidecar log from an earlier run must not be read as this run's.
newcalls p4; out="$work/p4"
printf 'GEMINI_SIDECAR: REJECT -- stale\n' > "$out.gemini-sidecar.log"
ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > /dev/null 2>&1
grep -q 'stale' "$out.data.log" && bad "a stale sidecar REJECT reached the verdict" \
  || ok "a stale sidecar log is cleared before the run"

# --- 10. the runner must be executable in git ----------------------------------
# panel-review.sh runs it directly, and a file authored on Windows commits as
# 100644, which macOS refuses to run.
if git -C "$here/.." rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  for f in gemini-sidecar.sh tests/gemini-sidecar.test.sh tests/gemini-sidecar-context.test.sh; do
    git -C "$here/.." ls-files -s "$f" | grep -q '^100755 ' \
      && ok "$f is mode 100755 in git" || bad "$f is not mode 100755 in git"
  done
fi

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'gemini-sidecar: ALL PASS\n'; exit 0
else
  printf 'gemini-sidecar: %d FAILURE(S)\n' "$fails"; exit 1
fi
