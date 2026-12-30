#!/usr/bin/env bash
# Verifies the opt-in Gemini sidecar reviewer (gemini-sidecar.sh) and how the
# panel uses it (ARL_GEMINI_SIDECAR=1).
#
# The sidecar exists to make a Gemini review cheap enough to run on agy's small
# quota: one call for the data and ui briefs, trimmed context, a delta on a
# re-review, and only for diffs that touch data-risk paths. Two rules matter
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
# Overwrite a file mid-review, the way a second review reusing the path would.
[ -n "${ARL_STUB_CLOBBER:-}" ] && cp "${ARL_STUB_CLOBBER%%=*}" "${ARL_STUB_CLOBBER#*=}"
case "${ARL_STUB_MODE:-ok}" in
  noresult) echo 'Error: quota exhausted for model' >&2; exit "${ARL_STUB_RC:-1}" ;;
esac
ARL_R="${ARL_STUB_RESPONSE:-checked the data and ui briefs\nVERDICT: APPROVE}" \
ARL_S="${ARL_STUB_STATUS:-SUCCESS}" "$ARL_STUB_PY" -c '
import json, os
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
unset ARL_REVIEW_KEY ARL_GEMINI_SIDECAR ARL_GEMINI_SIDECAR_PATHS ARL_GEMINI_SIDECAR_MAX_BYTES
export ARL_GEMINI_STATE_DIR="$work/state"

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
# v2: the same change to 001, a different line in 002.
sed 's/FIRST_VERSION_MARKER/SECOND_VERSION_MARKER/' "$work/v1.diff" > "$work/v2.diff"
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

# --- 8. delta re-reviews --------------------------------------------------------
key='repo#7'
newcalls d1; out="$work/d1"
run_sidecar "$out" "$work/v1.diff" ARL_REVIEW_KEY="$key" \
  ARL_STUB_RESPONSE='PRIOR_FINDING_MARKER in 002\nVERDICT: REJECT -- bad column'
allin | grep -q 'UNCHANGED_HUNK_MARKER' && ok "the first review with a key is a full review" \
  || bad "first keyed review was not full"
ls "$ARL_GEMINI_STATE_DIR" 2>/dev/null | grep -q . \
  && ok "state is saved outside the repo under ARL_GEMINI_STATE_DIR" || bad "no state saved"
find "$repo" -name 'last*' | grep -q . && bad "state was written into the repo" || ok "nothing written into the repo"

newcalls d2; out="$work/d2"
run_sidecar "$out" "$work/v2.diff" ARL_REVIEW_KEY="$key"
[ "$(calls)" -eq 1 ] && ok "the re-review is one call" || bad "re-review made $(calls) calls"
allin | grep -q 'SECOND_VERSION_MARKER' && ok "the re-review carries what changed" \
  || bad "the re-review lost the new change"
allin | grep -q 'UNCHANGED_HUNK_MARKER' \
  && bad "the re-review resent the unchanged part of the change" \
  || ok "the re-review leaves out what did not change"
allin | grep -q 'PRIOR_FINDING_MARKER' && ok "the re-review carries Gemini's prior findings" \
  || bad "prior findings missing"
allin | grep -qi 'confirm' && ok "the re-review asks Gemini to confirm each prior finding" \
  || bad "the re-review does not ask about prior findings"
grep -q 'mode: delta' "$out.gemini-sidecar.log" && ok "the log names the delta mode" || bad "no delta mode in log"

newcalls d3; out="$work/d3"
run_sidecar "$out" "$work/v2.diff" ARL_REVIEW_KEY="$key"
[ "$(calls)" -eq 0 ] && ok "an unchanged head makes no call" || bad "an unchanged head called agy"
status_line "$out" | grep -q '^GEMINI_SIDECAR: APPROVE' \
  && ok "an unchanged head carries the last verdict" || bad "unchanged verdict: $(status_line "$out")"

newcalls nokey; out="$work/nokey"
run_sidecar "$out" "$work/v2.diff"
allin | grep -q 'UNCHANGED_HUNK_MARKER' && ok "no key means a full review" || bad "no-key review was not full"

# The earlier version cannot be rebuilt on this base: say so and review in full.
newcalls d4; out="$work/d4"
moved="$work/moved"; cp -r "$repo" "$moved"
printf 'CREATE TABLE b (id bigint);\n' > "$moved/db/002_more.sql"
sed 's/(id int);$/(id bigint);/' "$work/v2.diff" | sed '/^ CREATE TABLE a/s/bigint/int/' > "$work/v3.diff"
sed -i 's/SECOND_VERSION_MARKER/THIRD_VERSION_MARKER/' "$work/v3.diff"
( cd "$work" && env ARL_REVIEW_KEY="$key" bash "$sidecar" "$work/v3.diff" "$out" "ctx" "$moved" ) > /dev/null 2>&1
grep -q 'delta re-review unavailable' "$out.gemini-sidecar.log" \
  && ok "an interdiff that cannot be built is logged" || bad "no fallback note in the log"
allin | grep -q 'UNCHANGED_HUNK_MARKER' && ok "and the review falls back to full" \
  || bad "fallback was not a full review"

# A run where agy failed leaves no state, so the next one is full.
newcalls f1; out="$work/f1"
run_sidecar "$out" "$work/v1.diff" ARL_REVIEW_KEY='repo#8' ARL_STUB_MODE=noresult
newcalls f2; out="$work/f2"
run_sidecar "$out" "$work/v2.diff" ARL_REVIEW_KEY='repo#8'
allin | grep -q 'UNCHANGED_HUNK_MARKER' && ok "a failed run saves no state" \
  || bad "a failed run left state behind"

# --- 8b. what the interdiff and the carried verdict must not miss ------------
# Codex review 2026-12-30: an interdiff of stripped lines missed a mode-only or
# final-newline-only change and carried the old verdict, and the carried verdict
# ignored changed rules, context and base.
carry_case() {   # carry_case <name> <diff_v1> <diff_v2> [env for run 2...]
  local name="$1" d1="$2" d2="$3"; shift 3
  newcalls "$name-1"; run_sidecar "$work/$name-1" "$d1" ARL_REVIEW_KEY="carry-$name"
  newcalls "$name-2"; run_sidecar "$work/$name-2" "$d2" ARL_REVIEW_KEY="carry-$name" "$@"
}
# Mode only: the same content, now executable.
awk '/^--- a\/db\/002_more.sql/{print "old mode 100644"; print "new mode 100755"} {print}' \
  "$work/v1.diff" > "$work/v1-mode.diff"
carry_case mode "$work/v1.diff" "$work/v1-mode.diff"
[ "$(calls)" -eq 1 ] && allin | grep -q 'new mode 100755' \
  && ok "a mode-only change since the last review is reviewed, not carried" \
  || bad "a mode-only change was carried ($(calls) calls)"
# Final newline only.
{ cat "$work/v1.diff"; printf '%s\n' '\ No newline at end of file'; } > "$work/v1-nonl.diff"
carry_case nonl "$work/v1.diff" "$work/v1-nonl.diff"
[ "$(calls)" -eq 1 ] && ok "a final-newline-only change is reviewed, not carried" \
  || bad "a final-newline-only change was carried"
# Same diff, other context: a fresh review.
newcalls ctx-1; run_sidecar "$work/ctx-1" "$work/v1.diff" ARL_REVIEW_KEY=carry-ctx
newcalls ctx-2
( cd "$work" && ARL_REVIEW_KEY=carry-ctx bash "$sidecar" "$work/v1.diff" "$work/ctx-2" "other context" "$repo" ) >/dev/null 2>&1
[ "$(calls)" -eq 1 ] && ok "changed context means the verdict is not carried" \
  || bad "a verdict was carried across changed context"
# Other diff AND other context: a full review, not a delta, since the new context
# may bear on the parts that did not change (Codex review, round 2).
newcalls cd-1; run_sidecar "$work/cd-1" "$work/v1.diff" ARL_REVIEW_KEY=carry-cd
newcalls cd-2
( cd "$work" && ARL_REVIEW_KEY=carry-cd bash "$sidecar" "$work/v2.diff" "$work/cd-2" "other context" "$repo" ) >/dev/null 2>&1
allin | grep -q 'UNCHANGED_HUNK_MARKER' && grep -q 'review context changed' "$work/cd-2.gemini-sidecar.log" \
  && ok "changed context means a full review, not a delta" \
  || bad "changed context still got a delta"
# The diff file changing while Gemini reads it: the version reviewed is the one saved.
cp "$work/v1.diff" "$work/moving.diff"
newcalls mv-1
run_sidecar "$work/mv-1" "$work/moving.diff" ARL_REVIEW_KEY=carry-mv ARL_STUB_CLOBBER="$work/v2.diff=$work/moving.diff"
newcalls mv-2; run_sidecar "$work/mv-2" "$work/v2.diff" ARL_REVIEW_KEY=carry-mv
[ "$(calls)" -eq 1 ] && allin | grep -q 'SECOND_VERSION_MARKER' \
  && ok "a diff rewritten mid-review is not saved as reviewed" \
  || bad "the rewritten diff was saved with the earlier verdict ($(calls) calls)"
# A split re-review: each part answers only for the files it holds, so a fix in
# one part is not marked NOT FIXED by another (Codex review, round 3).
sed -e 's/FIRST_VERSION_MARKER/BOTH_B_MARKER/' -e 's/UNCHANGED_HUNK_MARKER/BOTH_A_MARKER/' \
  "$work/v1.diff" > "$work/v4.diff"
newcalls sp-1; run_sidecar "$work/sp-1" "$work/v1.diff" ARL_REVIEW_KEY=carry-sp \
  ARL_STUB_RESPONSE='[data] 002 column\nVERDICT: REJECT -- bad column'
newcalls sp-2; run_sidecar "$work/sp-2" "$work/v4.diff" ARL_REVIEW_KEY=carry-sp ARL_GEMINI_SIDECAR_MAX_BYTES=1
[ "$(calls)" -eq 2 ] && allin | grep -q 'answer OTHER PART' \
  && ok "a split re-review tells each part to leave other parts' findings to them" \
  || bad "a split re-review does not scope prior findings by part ($(calls) calls)"

# Same diff, other repository rules: a fresh, full review.
printf '## SQL\npaths: *.sql\n\n- RULES_MARKER: never drop a column.\n' > "$work/rules.md"
carry_case rules "$work/v1.diff" "$work/v1.diff" ARL_RULES_FILE="$work/rules.md"
[ "$(calls)" -eq 1 ] && allin | grep -q 'UNCHANGED_HUNK_MARKER' && allin | grep -q RULES_MARKER \
  && ok "changed rules mean a full review" || bad "changed rules did not force a full review"
# Same change on a base that moved under a touched file: a fresh, full review.
# The hunk has context on both sides, so it still applies after line 10 changes.
mbrepo="$work/mbrepo"; mkdir -p "$mbrepo/db"
for i in $(seq 1 10); do printf 'SELECT %s;\n' "$i"; done > "$mbrepo/db/003_mb.sql"
cat > "$work/mb.diff" <<'DIFF'
diff --git a/db/003_mb.sql b/db/003_mb.sql
--- a/db/003_mb.sql
+++ b/db/003_mb.sql
@@ -2,5 +2,6 @@
 SELECT 2;
 SELECT 3;
 SELECT 4;
+SELECT MB_HUNK_MARKER;
 SELECT 5;
 SELECT 6;
DIFF
movedbase="$work/movedbase"; cp -r "$mbrepo" "$movedbase"
sed -i 's/^SELECT 10;$/SELECT BASE_MOVED_MARKER;/' "$movedbase/db/003_mb.sql"
newcalls mb-1
( cd "$work" && ARL_REVIEW_KEY=carry-mb bash "$sidecar" "$work/mb.diff" "$work/mb-1" "test context" "$mbrepo" ) >/dev/null 2>&1
newcalls mb-2
( cd "$work" && ARL_REVIEW_KEY=carry-mb bash "$sidecar" "$work/mb.diff" "$work/mb-2" "test context" "$movedbase" ) >/dev/null 2>&1
[ "$(calls)" -eq 1 ] && allin | grep -q 'MB_HUNK_MARKER' \
  && ok "a base that moved under a touched file means a full review" \
  || bad "a moved base was carried or reviewed as a delta ($(calls) calls)"
grep -q 'base of the change moved' "$work/mb-2.gemini-sidecar.log" \
  && ok "the moved base is named in the log" || bad "no moved-base note"

# A base whose touched file changed mode only: a fresh, full review. Runs only
# where the file system keeps the executable bit (not on Windows).
modebase="$work/modebase"; cp -r "$mbrepo" "$modebase"; chmod -x "$modebase/db/003_mb.sql"
modebase2="$work/modebase2"; cp -r "$mbrepo" "$modebase2"; chmod +x "$modebase2/db/003_mb.sql"
if "$ARL_STUB_PY" -c 'import os, sys; sys.exit(0 if os.access(sys.argv[1], os.X_OK) and not os.access(sys.argv[2], os.X_OK) else 1)' \
     "$modebase2/db/003_mb.sql" "$modebase/db/003_mb.sql" 2>/dev/null; then
  newcalls bm-1
  ( cd "$work" && ARL_REVIEW_KEY=carry-bm bash "$sidecar" "$work/mb.diff" "$work/bm-1" "test context" "$modebase2" ) >/dev/null 2>&1
  newcalls bm-2
  ( cd "$work" && ARL_REVIEW_KEY=carry-bm bash "$sidecar" "$work/mb.diff" "$work/bm-2" "test context" "$modebase" ) >/dev/null 2>&1
  [ "$(calls)" -eq 1 ] && ok "a base whose touched file changed mode means a full review" \
    || bad "a base mode change carried the old verdict"
else
  printf '  skip a base mode change (this file system does not keep the executable bit)\n'
fi

# Two reviews of one key at once: the second neither reads nor writes the state.
key2='repo#9'
newcalls k1; run_sidecar "$work/k1" "$work/v1.diff" ARL_REVIEW_KEY="$key2"
sdir="$(ls -d "$ARL_GEMINI_STATE_DIR"/repo_9-* | head -1)"
before="$(cksum < "$sdir/state.json" 2>/dev/null)"
mkdir "$sdir.lock"
newcalls k2; run_sidecar "$work/k2" "$work/v2.diff" ARL_REVIEW_KEY="$key2"
rmdir "$sdir.lock"
allin | grep -q 'UNCHANGED_HUNK_MARKER' && ok "a key already in use gets a full review" \
  || bad "a busy key was used for a delta"
grep -q 'another review of this key' "$work/k2.gemini-sidecar.log" \
  && ok "the busy key is named in the log" || bad "no busy-key note"
[ -n "$before" ] && [ "$(cksum < "$sdir/state.json")" = "$before" ] \
  && ok "a review that did not hold the key leaves its state alone" \
  || bad "the state was rewritten without the key's lock"
[ "$(ls "$sdir" | grep -vc '^state.json$')" -eq 0 ] \
  && ok "the state is one file, replaced whole" || bad "the state is split across files: $(ls "$sdir")"

# --- 9. panel integration --------------------------------------------------------
codex_panel="correctness=codex:gpt-6.1-sol,data=codex:gpt-6.1-sol,ui=codex:gpt-6.1-sol"
last_verdict() { grep -E '^[[:space:]]*VERDICT[[:space:]]*:' "$1" 2>/dev/null | tail -1; }

newcalls p0; out="$work/p0"
ARL_PANEL="$codex_panel" bash "$panel" "$work/v1.diff" "$out" "ctx" "$repo" > /dev/null 2>&1
[ "$(calls)" -eq 0 ] && ok "the panel makes no Gemini call unless ARL_GEMINI_SIDECAR=1" \
  || bad "the default panel called agy"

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
