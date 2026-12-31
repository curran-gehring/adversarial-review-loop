#!/usr/bin/env bash
# Pins delta re-reviews (review_delta.py, wired into panel-review.sh).
#
# A re-review of the same change (ARL_REVIEW_KEY, or the caller's git branch)
# sends each lens only what changed since its last review, its open findings,
# and the list of files the pull request changes, and runs it in a copy of the
# repo at the previous head. The first review, and any review a delta cannot
# safely follow, is a full one, and the log says why. An APPROVE clears an
# earlier REJECT only when the lens confirms each finding fixed, and every lens
# log states its review chain back to a full review. Fake codex and claude
# binaries record what they were given; no test calls a real model.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

# Portable across GNU and BSD/macOS tools and bash 3.2: no sed -i, md5sum or
# touch -d, and Python by whichever name runs.
for PY in ${ARL_PYTHON:-} python3 python py; do
  command -v "$PY" >/dev/null 2>&1 && "$PY" -c pass >/dev/null 2>&1 && break
  PY=""
done
[ -n "$PY" ] || { echo "no working Python for the test" >&2; exit 2; }
# The interpreter itself, not a launcher: a shim (~/bin/python3 on the Dev PC)
# can depend on the HOME the tests replace.
PY="$("$PY" -c 'import sys; print(sys.executable)' | tr -d '\r')"
command -v cygpath >/dev/null 2>&1 && PY="$(cygpath -u "$PY")"
export ARL_TEST_PY="$PY"
sedi() { sed "$1" "$2" > "$2.sedtmp" && mv "$2.sedtmp" "$2"; }   # sedi <script> <file>
sum_of() { cat "$@" | cksum; }

work="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/home/.codex" "$work/calls" "$work/say"
# A copy of the gate, so one test can change a brief without touching the repo.
mkdir -p "$work/arl"
( cd "$here/.." && tar --exclude=.git -cf - . ) | tar -xf - -C "$work/arl"
GATE="$work/arl/gate.sh"

# One fake reviewer for both families: it records its prompt, stdin and folder,
# and answers with say/<lens> (default: a plain APPROVE). The codex fake wraps
# its answer the way the codex CLI prints one.
cat > "$work/bin/fake-reviewer" <<'STUB'
#!/usr/bin/env bash
fam="$1"; shift
d="$ARL_STUB_DIR"; t="$d/calls/tmp.$$"
cat > "$t"
# codex takes its prompt on argv, claude on stdin: look for the lens in both.
lens="$( { printf '%s\n' "$@"; cat "$t"; } | grep -oE 'You are the [a-z]+ lens' | head -1 | awk '{print $4}')"
n="$fam.$lens.$$"
printf '%s\n' "$@" > "$d/calls/$n.argv"
[ "$fam" = claude ] && cat "$t" >> "$d/calls/$n.argv"
mv "$t" "$d/calls/$n.stdin"
pwd > "$d/calls/$n.pwd"
ls -A . > "$d/calls/$n.ls"
cp app.py "$d/calls/$n.app" 2>/dev/null
say="$d/say/$lens"
if [ "$fam" = codex ]; then
  printf 'codex\n'
  if [ -f "$say" ]; then cat "$say"; else printf 'checked the change\nVERDICT: APPROVE\n'; fi
  printf 'tokens used\n1234\n'
else
  if [ -f "$say" ]; then cat "$say"; else printf 'checked the change\nVERDICT: APPROVE\n'; fi
fi
STUB
printf '#!/usr/bin/env bash\nexec "%s/bin/fake-reviewer" codex "$@"\n' "$work" > "$work/bin/codex"
printf '#!/usr/bin/env bash\nexec "%s/bin/fake-reviewer" claude "$@"\n' "$work" > "$work/bin/claude"
chmod +x "$work/bin/fake-reviewer" "$work/bin/codex" "$work/bin/claude"

# --- fixture: a base commit and three versions of one change ----------------
src="$work/src"; mkdir -p "$src"
git -C "$src" init -q -b main
git -C "$src" config user.email t@example.com; git -C "$src" config user.name t; git -C "$src" config core.autocrlf false
for i in $(seq 1 60); do echo "line $i"; done > "$src/app.py"
for i in $(seq 1 60); do echo "util $i"; done > "$src/util.py"
git -C "$src" add -A && git -C "$src" commit -q -m base
base_sha="$(git -C "$src" rev-parse HEAD)"
git -C "$src" checkout -q -b feat/x
sedi 's/^line 5$/line 5 changed/; s/^line 15$/line 15 changed/; s/^line 25$/line 25 BUG/; s/^line 45$/line 45 changed/' "$src/app.py"
sedi 's/^util 10$/util 10 changed/; s/^util 30$/util 30 changed/; s/^util 50$/util 50 changed/' "$src/util.py"
git -C "$src" commit -q -am v1; v1="$(git -C "$src" rev-parse HEAD)"
sedi 's/^line 25 BUG$/line 25 fixed/' "$src/app.py"
git -C "$src" commit -q -am v2; v2="$(git -C "$src" rev-parse HEAD)"
sedi 's/^util 40$/util 40 changed/' "$src/util.py"
git -C "$src" commit -q -am v3; v3="$(git -C "$src" rev-parse HEAD)"
git -C "$src" checkout -q -b v4 "$v1"
sedi 's/^util 40$/util 40 changed/' "$src/util.py"
git -C "$src" commit -q -am v4; v4="$(git -C "$src" rev-parse HEAD)"
git -C "$src" checkout -q feat/x
for v in v1 v2 v3 v4; do
  git -C "$src" -c core.autocrlf=false diff --no-color "$base_sha" "${!v}" > "$work/$v.diff"
done
base="$work/base"; mkdir -p "$base"
git -C "$src" archive "$base_sha" | tar -x -C "$base"
base_sum="$(sum_of "$base"/*.py)"

# run <name> [VAR=value ...] -- run the gate on <diff> from <cwd>.
run() {   # run <name> <diff> <cwd> [VAR=value ...]
  local name="$1" diff="$2" cwd="$3"; shift 3
  rm -f "$work/calls/"*
  ( cd "$cwd" && env -u ARL_REVIEW_KEY -u ARL_DELTA -u ARL_REVIEW_FULL -u OPENROUTER_API_KEY -u ARL_PROXY_TOKEN -u ARL_RULES_FILE PATH="$work/bin:$PATH" HOME="$work/home" \
      ARL_STUB_DIR="$work" ARL_GEMINI_SIDECAR=0 ARL_PRIMARY_MODEL=claude ARL_DELTA_STATE="$work/state" \
      "$@" bash "$GATE" "$diff" "$work/out.$name" "ctx" "$base" ) > "$work/$name.stdout" 2>&1
}
calls() { ls "$work/calls/" | grep -c "\.$1\$"; }
stdin_of() { cat "$work/calls/"*".$1."*.stdin 2>/dev/null; }   # stdin_of <lens>
file_of() { ls "$work/calls/"*".$1."*".$2" 2>/dev/null | head -1; }
verdict() { grep -E '^[[:space:]]*VERDICT[[:space:]]*:' "$work/out.$1.$2.log" | tail -1; }
say() { printf '%b' "$2" > "$work/say/$1"; }
quiet() { rm -f "$work/say/"*; }

# --- off by default -------------------------------------------------------------
quiet
run off "$work/v1.diff" "$work" ARL_REVIEW_KEY=k0
[ ! -e "$work/state" ] && ok "without ARL_DELTA=1 nothing is saved" || bad "state saved with delta off"
grep -q 'REVIEW CHAIN' "$work/out.off.correctness.log" && bad "delta off still wrote a chain" || ok "and no chain is written"

# --- round 1: always a full review ----------------------------------------------
say correctness 'line 25 is a BUG-ONE finding\nVERDICT: REJECT -- line 25 is wrong\n'
run r1 "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1
[ "$(calls stdin)" -eq 3 ] && ok "round 1 runs all three lenses" || bad "round 1 ran $(calls stdin) lenses: $(cat "$work/r1.stdout")"
cmp -s <(stdin_of data) "$work/v1.diff" && ok "round 1 sends the full diff" || bad "round 1 stdin was not the full diff"
grep -q 'delta review: correctness: FULL -- first review' "$work/r1.stdout" && ok "and says it is the first review" \
  || bad "no first-review line: $(grep 'delta review' "$work/r1.stdout")"
grep -qE '^REVIEW CHAIN \(correctness, codex:[^)]*\): full@[0-9a-f]{12} REJECT' "$work/out.r1.correctness.log" \
  && ok "the lens log states its chain" || bad "chain: $(grep CHAIN "$work/out.r1.correctness.log")"
[ "$(cat "$(file_of data pwd)")" = "$(cd "$base" && pwd)" ] && ok "a full review runs in repo_dir" || bad "full ran in $(cat "$(file_of data pwd)")"

# --- round 2: a delta ----------------------------------------------------------------
say correctness 'PRIOR R1.1: FIXED -- line 25\nVERDICT: APPROVE\n'
run r2 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1
[ "$(calls stdin)" -eq 3 ] && ok "round 2 re-runs every lens, approved ones too" || bad "round 2 ran $(calls stdin) lenses"
s="$(stdin_of correctness)"
printf '%s' "$s" | grep -q '^+line 25 fixed' && printf '%s' "$s" | grep -q '^-line 25 BUG' \
  && ok "the delta holds the change since the last review" || bad "delta stdin: $s"
printf '%s' "$s" | grep -q 'line 5 changed' && bad "the delta repeated an unchanged hunk" || ok "and not the parts already reviewed"
printf '%s' "$s" | grep -q 'BUG-ONE finding' && ok "it carries the lens's open findings" || bad "no prior findings in stdin"
printf '%s' "$s" | grep -q '^- app.py$' && ok "and lists every file the pull request changes" || bad "no file list"
stdin_of data | grep -q 'no open findings' && ok "an approving lens is told it has none" || bad "data stdin: $(stdin_of data | head -20)"
printf '%s' "$s" | grep -q 'R1.1' && ok "the open finding is named R1.1 (round 1, finding 1)" || bad "no finding id in stdin"
grep -q 'FINDING n:' "$(file_of data argv)" && ok "every lens is asked to number its blocking findings" || bad "no FINDING rule in the prompt"
grep -q 'DELTA RE-REVIEW' "$(file_of correctness argv)" && grep -q 'covers the WHOLE pull request' "$(file_of correctness argv)" \
  && ok "the brief says the verdict covers the whole pull request" || bad "no delta brief in the prompt"
pw="$(cat "$(file_of correctness pwd)")"
[ "$pw" != "$(cd "$base" && pwd)" ] && grep -q '^line 25 BUG$' "$(file_of correctness app)" \
  && ok "the lens runs in a copy at the previous head" || bad "ran in $pw"
grep -q '^\.arl-review$' "$(file_of correctness ls)" && ok "with the whole pull-request diff beside it" || bad "no .arl-review in the copy"
[ "$(verdict r2 correctness)" = "VERDICT: APPROVE" ] && ok "a confirmed fix clears the REJECT" || bad "r2 correctness: $(verdict r2 correctness)"
grep -qE '^REVIEW CHAIN \(correctness, [^)]*\): full@[0-9a-f]{12} REJECT -> delta@[0-9a-f]{12} APPROVE' "$work/out.r2.correctness.log" \
  && ok "the chain runs from the full review to this head" || bad "chain: $(grep CHAIN "$work/out.r2.correctness.log")"
[ "$(sum_of "$base"/*.py)" = "$base_sum" ] && ok "repo_dir is untouched" || bad "repo_dir changed"

# --- an APPROVE that does not confirm the fix is a REJECT ------------------------------
say correctness 'FINDING 1: finding-A on line 25\nFINDING 2: finding-B in util\nVERDICT: REJECT -- finding-A and finding-B\n'
run k2a "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k2
say correctness 'looks fine now\nPRIOR FINDINGS: ALL FIXED\nVERDICT: APPROVE\n'
run k2b "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k2
verdict k2b correctness | grep -q '^VERDICT: REJECT -- delta re-review: .*R1.1.*R1.2' \
  && ok "an APPROVE that does not confirm each finding by id counts as REJECT" || bad "k2b: $(verdict k2b correctness)"
say correctness 'PRIOR R1.1: FIXED\nVERDICT: APPROVE\n'
run k2c "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k2
stdin_of correctness | grep -q 'finding-B' && ok "an unconfirmed finding stays open into the next round" || bad "finding-B dropped"
verdict k2c correctness | grep -q '^VERDICT: REJECT -- delta re-review: .*R1.2' && ! verdict k2c correctness | grep -q 'R1.1' \
  && ok "confirming one of two keeps only the other open" || bad "k2c: $(verdict k2c correctness)"
say correctness 'PRIOR R1.2: NOT FIXED -- still\nVERDICT: APPROVE\n'
cp "$work/v3.diff" "$work/v3b.diff"; printf 'diff --git a/new.txt b/new.txt\nnew file mode 100644\n--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1 @@\n+hello\n' >> "$work/v3b.diff"
run k2x "$work/v3b.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k2
verdict k2x correctness | grep -q '^VERDICT: REJECT' && ok "a NOT FIXED answer keeps it rejected" || bad "k2x: $(verdict k2x correctness)"
say correctness 'PRIOR R1.2: FIXED\nVERDICT: APPROVE\n'
run k2d "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k2
[ "$(verdict k2d correctness)" = "VERDICT: APPROVE" ] && ok "confirming the last one clears it" || bad "k2d: $(verdict k2d correctness)"
grep -qE 'full@[0-9a-f]{12} REJECT -> delta@[0-9a-f]{12} REJECT -> delta@[0-9a-f]{12} REJECT -> delta@[0-9a-f]{12} REJECT -> delta@[0-9a-f]{12} APPROVE' \
  "$work/out.k2d.correctness.log" && ok "and the chain shows every round" || bad "chain: $(grep CHAIN "$work/out.k2d.correctness.log")"

# --- when a delta is not safe, the review is full and says why ----------------------
quiet
full_because() {   # full_because <name> <reason regex> <what>
  if grep -qE "delta review: correctness: FULL -- $2" "$work/$1.stdout" && cmp -s <(stdin_of correctness) "$3"; then
    ok "full review: $4"
  else
    bad "$4: $(grep 'delta review' "$work/$1.stdout" | head -3)"
  fi
}
run f0 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1
full_because f0 'nothing changed since the last review' "$work/v2.diff" "the same head again"
run f1 "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_REVIEW_FULL=1
full_because f1 'ARL_REVIEW_FULL=1' "$work/v3.diff" "ARL_REVIEW_FULL=1 forces it"
run f1b "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1
grep -q 'delta review: correctness: DELTA' "$work/f1b.stdout" && ok "and a forced full review starts a new chain" || bad "f1b: $(grep 'delta review' "$work/f1b.stdout")"
run f2 "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_CODEX_MODEL=gpt-other
full_because f2 'the reviewer changed' "$work/v3.diff" "a different reviewer model"
run f3 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_DELTA_MAX_SHARE=0.01 ARL_CODEX_MODEL=gpt-other
full_because f3 'the change since the last review is .* of the full diff' "$work/v2.diff" "a delta that is most of the diff"
run f4 "$work/v3.diff" "$work" ARL_DELTA=1
full_because f4 'no review key' "$work/v3.diff" "no key and no git branch to name one"
touch -t 200101010000 "$base/util.py"
run f5 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1
full_because f5 'the base changed' "$work/v2.diff" "repo_dir (the base) changed"
printf '## Rules\npaths: *\nrule one\n' > "$work/rules.md"
run f6a "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_RULES_FILE="$work/rules.md"
printf '## Rules\npaths: *\nrule two\n' > "$work/rules.md"
run f6 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_RULES_FILE="$work/rules.md"
full_because f6 'the repository review rules changed' "$work/v2.diff" "changed review rules"
grep -q 'rule two' "$(file_of correctness argv)" && ok "and the rules still reach the lens" || bad "rules missing from the prompt"
run f7a "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_RULES_FILE="$work/rules.md"
run f7 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_RULES_FILE="$work/rules.md"
grep -q 'delta review: correctness: DELTA' "$work/f7.stdout" && grep -q 'rule two' "$(file_of correctness argv)" \
  && ok "a delta lens gets the rules for the whole pull request" || bad "f7: $(grep 'delta review' "$work/f7.stdout")"
sedi 's/Review ONLY data & persistence/Review ONLY data and persistence/' "$work/arl/lenses.sh"
run f8 "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k1 ARL_RULES_FILE="$work/rules.md"
full_because f8 'the review briefs changed' "$work/v3.diff" "changed briefs"
sedi 's/Review ONLY data and persistence/Review ONLY data \& persistence/' "$work/arl/lenses.sh"

# A lens whose last round produced no verdict reviews in full; the others go on.
printf '' > "$work/say/data"
run k3a "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k3
quiet
run k3b "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k3
grep -q 'delta review: data: FULL -- the last review of this lens gave no verdict' "$work/k3b.stdout" \
  && grep -q 'delta review: correctness: DELTA' "$work/k3b.stdout" \
  && ok "a lens with no verdict last time reviews in full, the others in delta" || bad "k3b: $(grep 'delta review' "$work/k3b.stdout")"

# A verdict that is neither APPROVE nor REJECT is no verdict.
say data 'checked\nVERDICT: APPROV\n'
run k4a "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k4
quiet
run k4b "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k4
grep -q 'delta review: data: FULL -- the last review of this lens gave no verdict' "$work/k4b.stdout" \
  && ok "a malformed verdict is no verdict, so the next review is full" || bad "k4b: $(grep 'delta review' "$work/k4b.stdout")"

# Every finding id is kept, however long the review.
long="$(printf 'FINDING 1: first-blocker\n'; for i in $(seq 1 400); do printf 'detail line %s of a long review\n' "$i"; done; printf 'FINDING 2: second-blocker\nVERDICT: REJECT -- two\n')"
printf '%s\n' "$long" > "$work/say/correctness"
run k5a "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k5
say correctness 'PRIOR R1.2: FIXED\nVERDICT: APPROVE\n'
run k5b "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k5
stdin_of correctness | grep -q 'first-blocker' && verdict k5b correctness | grep -q 'not confirmed fixed: R1.1' \
  && ok "a finding early in a long review keeps its id and text" || bad "k5b: $(verdict k5b correctness)"

# The saved diff and the chain are one record: a state whose diff does not
# rebuild its own head is not trusted.
quiet
run k6a "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k6
sf="$(grep -l '"key": "k6"' "$work"/state/*/state.json)"
"$PY" - "$sf" "$work/v2.diff" <<'PY'
import json, sys
st = json.load(open(sys.argv[1])); st["diff"] = open(sys.argv[2]).read()
json.dump(st, open(sys.argv[1], "w"))
PY
run k6b "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k6
grep -q 'delta review: correctness: FULL -- the saved review state does not match its own diff' "$work/k6b.stdout" \
  && ok "a saved diff that does not match its chain means a full review" || bad "k6b: $(grep 'delta review' "$work/k6b.stdout")"

# A reviewer that cannot open files (OpenRouter) always reviews in full.
mkdir -p "$work/or"
( cd "$work" && . "$work/arl/lenses.sh" \
    && export ARL_LENS_CORRECTNESS ARL_LENS_DATA ARL_LENS_UI ARL_LENS_RULES ARL_LENS_RULES_CLAUDE ARL_DELTA_FINDING_RULE \
    && "$PY" "$work/arl/review_delta.py" plan --key k5 --state "$work/state" \
    --diff "$work/v3.diff" --repo "$base" --work "$work/or" \
    --reviewers "correctness=codex:gpt-6.1-sol,data=openrouter:openai/gpt-6.1-sol,ui=codex:gpt-6.1-sol" ) > "$work/or.out" 2>&1
grep -q 'data: FULL -- this reviewer cannot open files' "$work/or.out" && ok "an OpenRouter lens is never a delta" \
  || bad "or: $(cat "$work/or.out")"
( cd "$work" && . "$work/arl/lenses.sh" \
    && export ARL_LENS_CORRECTNESS ARL_LENS_DATA ARL_LENS_UI ARL_LENS_RULES ARL_LENS_RULES_CLAUDE ARL_DELTA_FINDING_RULE \
    && "$PY" "$work/arl/review_delta.py" plan --key k5 --state "$work/state" \
    --diff "$work/v3.diff" --repo "$base" --work "$work/gm" \
    --reviewers "correctness=codex:gpt-6.1-sol,data=gemini:gemini-4-neon-high,ui=codex:gpt-6.1-sol" ) > "$work/gm.out" 2>&1
grep -q 'data: FULL -- this reviewer cannot open files' "$work/gm.out" && ok "nor is a Gemini panel lens (it has no files either)" \
  || bad "gm: $(cat "$work/gm.out")"

# The interdiff names each file once, even one under a real new/ or prev/ folder.
( cd "$work/arl" && "$PY" -c '
from review_delta import _fix_paths as f
cases = {
  "--- a/prev/new/app.py": "--- a/new/app.py",
  "+++ b/new/prev/x.py": "+++ b/prev/x.py",
  "diff --git a/prev/new/app.py b/prev/new/app.py": "diff --git a/new/app.py b/new/app.py",
  "diff --git a/prev/src/a.py b/new/src/a.py": "diff --git a/src/a.py b/src/a.py",
  "diff --git \"a/prev/caf\\303\\251\" \"b/new/caf\\303\\251\"": "diff --git \"a/caf\\303\\251\" \"b/caf\\303\\251\"",
  "--- /dev/null": "--- /dev/null",
}
bad = [(k, f(k), v) for k, v in cases.items() if f(k) != v]
print("BAD", bad) if bad else print("ALL OK")
' ) > "$work/fix.out" 2>&1
grep -q '^ALL OK' "$work/fix.out" && ok "each interdiff path loses exactly its temporary prefix" || bad "paths: $(cat "$work/fix.out")"

# A pull request that only adds files still gets deltas.
printf 'diff --git a/n1.txt b/n1.txt\nnew file mode 100644\n--- /dev/null\n+++ b/n1.txt\n@@ -0,0 +1,3 @@\n+a\n+b\n+c\n' > "$work/n1.diff"
{ cat "$work/n1.diff"; printf 'diff --git a/n2.txt b/n2.txt\nnew file mode 100644\n--- /dev/null\n+++ b/n2.txt\n@@ -0,0 +1 @@\n+d\n'; } > "$work/n2.diff"
run k7a "$work/n1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k7 ARL_DELTA_MAX_SHARE=0.9
run k7b "$work/n2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=k7 ARL_DELTA_MAX_SHARE=0.9
grep -q 'delta review: correctness: DELTA' "$work/k7b.stdout" && ok "a pull request of new files only gets a delta" \
  || bad "k7b: $(grep 'delta review' "$work/k7b.stdout")"

# --- the caller's git branch names the review when no key is given -------------------
run g1 "$work/v1.diff" "$src" ARL_DELTA=1
run g2 "$work/v2.diff" "$src" ARL_DELTA=1
grep -q 'delta review: key .*#feat/x' "$work/g2.stdout" && grep -q 'delta review: correctness: DELTA' "$work/g2.stdout" \
  && ok "the caller's branch is the key when ARL_REVIEW_KEY is unset" || bad "g2: $(grep 'delta review' "$work/g2.stdout")"

# --- the Claude family gets the same delta --------------------------------------------
run c1 "$work/v1.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=kc ARL_PRIMARY_MODEL=codex
run c2 "$work/v2.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=kc ARL_PRIMARY_MODEL=codex
ls "$work/calls/" | grep -q '^claude\.' && stdin_of correctness | grep -q 'ONLY what changed since your last review' \
  && grep -q 'delta review: ui: DELTA' "$work/c2.stdout" && ok "Claude lenses get the delta too" || bad "c2: $(grep 'delta review' "$work/c2.stdout")"
grep -q '^line 25 BUG$' "$(file_of ui app)" \
  && ok "in the copy at the previous head" || bad "claude ran in $(cat "$(file_of ui pwd)")"
# A reply with no final newline keeps its verdict when the chain is added.
printf 'checked\nVERDICT: APPROVE' > "$work/say/ui"
run c3 "$work/v3.diff" "$work" ARL_DELTA=1 ARL_REVIEW_KEY=kc ARL_PRIMARY_MODEL=codex
[ "$(verdict c3 ui)" = "VERDICT: APPROVE" ] && grep -q '^REVIEW CHAIN (ui' "$work/out.c3.ui.log" \
  && ok "a verdict with no final newline survives the chain line" || bad "c3 ui: $(tail -2 "$work/out.c3.ui.log")"
quiet

# --- the Gemini sidecar keeps its own chain ------------------------------------------
cat > "$work/bin/agy" <<'STUB'
#!/usr/bin/env bash
d="$ARL_STUB_DIR"
cat > "$d/calls/agy.$$.in"
r="$d/say/sidecar"; [ -f "$r" ] || r=/dev/null
"$ARL_TEST_PY" - "$r" <<'PY'
import json, sys
text = open(sys.argv[1]).read() or "checked the data and ui briefs\nVERDICT: APPROVE\n"
print(json.dumps({"event": "init", "init": {"tools": ["read_file"], "permission_mode": "request-review"}}))
print(json.dumps({"event": "result", "result": {"status": "SUCCESS", "response": text}}))
PY
STUB
chmod +x "$work/bin/agy"
sc() { run "$@" ARL_DELTA=1 ARL_REVIEW_KEY=ks ARL_GEMINI_SIDECAR=1 ARL_GEMINI_BIN=agy ARL_GEMINI_SIDECAR_PATHS='*.py'; }
quiet; say sidecar '[data] finding-S on line 25\nVERDICT: REJECT -- finding-S\n'
sc s1 "$work/v1.diff" "$work"
verdict s1 data | grep -q 'gemini sidecar' && ok "a sidecar REJECT counts in round 1" || bad "s1 data: $(verdict s1 data); $(cat "$work/s1.stdout")"
say sidecar 'looks fine\nVERDICT: APPROVE\n'
sc s2 "$work/v2.diff" "$work"
req="$(cat "$work/calls/"agy.*.in 2>/dev/null)"
grep -q 'delta review: sidecar: DELTA' "$work/s2.stdout" && printf '%s' "$req" | grep -q 'finding-S' \
  && printf '%s' "$req" | grep -q 'ONLY what changed since your last review' \
  && ok "the sidecar gets a delta with its open findings" || bad "s2: $(grep 'delta review' "$work/s2.stdout")"
verdict s2 data | grep -q 'gemini sidecar.*not confirmed fixed: R1.1' \
  && ok "and its unconfirmed APPROVE still counts as a REJECT" || bad "s2 data: $(verdict s2 data)"
# A sidecar delta too big for one request reviews in full instead, so an open
# sidecar finding is never dropped unreviewed.
say sidecar '[data] still finding-S\nVERDICT: REJECT -- finding-S again\n'
rm -f "$work/calls/"agy.*
sc s2b "$work/v4.diff" "$work" ARL_GEMINI_SIDECAR_MAX_BYTES=1
grep -q 'delta review: sidecar: FULL -- its delta did not fit one request' "$work/s2b.stdout" \
  && verdict s2b data | grep -q 'gemini sidecar (data+ui): .*finding-S again' \
  && grep -q 'GEMINI_REVIEW CHAIN (sidecar, [^)]*): none -- its review was split into 2 requests' "$work/out.s2b.gemini-sidecar.log" \
  && ok "a sidecar delta that needs two requests reviews in full instead" || bad "s2b: $(grep -E 'delta review|sidecar' "$work/s2b.stdout"); $(verdict s2b data)"
say sidecar 'checked\nVERDICT: APPROVE\n'
sc s3 "$work/v2.diff" "$work"
grep -q 'delta review: sidecar: FULL -- the last review of this lens cannot be continued (its review was split into 2 requests' "$work/s3.stdout" \
  && ok "a split sidecar review is followed by a full one (its findings were numbered per request)" \
  || bad "s3: $(grep 'delta review: sidecar' "$work/s3.stdout")"
say sidecar '[data] finding-T\nVERDICT: REJECT -- finding-T\n'
sc s4 "$work/v3.diff" "$work"
say sidecar 'PRIOR R5.1: FIXED\nVERDICT: APPROVE\n'
sc s5 "$work/v2.diff" "$work"
[ "$(verdict s5 data)" = "VERDICT: APPROVE" ] && grep -qE '^GEMINI_REVIEW CHAIN \(sidecar, [^)]*\): full@[0-9a-f]+ APPROVE -> delta@[0-9a-f]+ REJECT -> delta@[0-9a-f]+ APPROVE' "$work/out.s5.gemini-sidecar.log" \
  && ok "a confirmed fix clears it, and the sidecar log states its chain" || bad "s5 data: $(verdict s5 data); $(grep 'delta review: sidecar' "$work/s5.stdout")"

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'delta: ALL PASS\n'; exit 0
else
  printf 'delta: %d FAILURE(S)\n' "$fails"; exit 1
fi
