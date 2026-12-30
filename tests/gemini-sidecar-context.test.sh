#!/usr/bin/env bash
# Verifies the Gemini sidecar's context trimming (gemini_sidecar.py trim).
#
# The sidecar sends Gemini each changed hunk with its whole enclosing function
# or class instead of whole files, because whole files were 75% of the tokens
# of a real review (tucker_bi #1134, ~263k of ~350k). The trimming has to be a
# deterministic script, never a model's choice, so Gemini's view stays its own.
# These tests pin what it keeps and what it leaves out, with real line numbers.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
helper="$here/../gemini_sidecar.py"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

for _py in ${ARL_PYTHON:-} python3 python py; do
  [ -n "$_py" ] || continue
  command -v "$_py" >/dev/null 2>&1 || continue
  "$_py" -c 'pass' >/dev/null 2>&1 || continue
  PY="$_py"; break
done
[ -n "${PY:-}" ] || { echo "no working Python for the test harness" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
head="$work/head"; mkdir -p "$head/src" "$head/db"

# --- fixtures: 400-line files with one 51-line function at lines 200-250 ----
{
  for i in $(seq 1 199); do printf 'x_%s = %s\n' "$i" "$i"; done
  printf 'def target(a):\n'
  for i in $(seq 201 249); do printf '    v%s = a + %s\n' "$i" "$i"; done
  printf "    return 'TARGET_END'\n"
  for i in $(seq 251 400); do printf 'y_%s = %s\n' "$i" "$i"; done
} > "$head/src/big.py"

{
  for i in $(seq 1 199); do printf 'const a%s = %s;\n' "$i" "$i"; done
  printf 'function target(a) {\n'
  for i in $(seq 201 249); do
    case "$i" in
      210) printf '  const s = "}"; // a brace in a string\n' ;;
      211) printf '  /* } another in a comment */\n' ;;
      *)   printf '  const v%s = a + %s;\n' "$i" "$i" ;;
    esac
  done
  printf '}\n'
  for i in $(seq 251 400); do printf 'const b%s = %s;\n' "$i" "$i"; done
} > "$head/src/big.ts"

for i in $(seq 1 400); do printf 'SELECT %s;\n' "$i"; done > "$head/db/big.sql"
for i in $(seq 1 50); do printf 'small line %s\n' "$i"; done > "$head/src/small.txt"
printf 'NEW_FILE_MARKER = 1\n' > "$head/src/added.py"

cat > "$work/change.diff" <<'DIFF'
diff --git a/src/big.py b/src/big.py
--- a/src/big.py
+++ b/src/big.py
@@ -225 +225 @@
-    v225 = a - 225
+    v225 = a + 225
diff --git a/src/big.ts b/src/big.ts
--- a/src/big.ts
+++ b/src/big.ts
@@ -225 +225 @@
-  const v225 = a - 225;
+  const v225 = a + 225;
diff --git a/db/big.sql b/db/big.sql
--- a/db/big.sql
+++ b/db/big.sql
@@ -200 +200 @@
-SELECT 0;
+SELECT 200;
@@ -230 +230 @@
-SELECT 0;
+SELECT 230;
diff --git a/src/small.txt b/src/small.txt
--- a/src/small.txt
+++ b/src/small.txt
@@ -25 +25 @@
-small line 0
+small line 25
diff --git a/src/added.py b/src/added.py
new file mode 100644
--- /dev/null
+++ b/src/added.py
@@ -0,0 +1 @@
+NEW_FILE_MARKER = 1
DIFF

"$PY" "$helper" trim --diff "$work/change.diff" --head "$head" > "$work/ctx.txt" 2> "$work/ctx.err"
rc=$?
[ "$rc" -eq 0 ] && ok "trim exits 0" || bad "trim exited $rc: $(head -c 300 "$work/ctx.err")"

# Print one file's section of the context (from its === header to the next).
section() { awk -v f="$1" '/^=== /{on = (index($0, "=== " f " ") == 1)} on' "$work/ctx.txt"; }

# --- Python: the whole enclosing function, real line numbers, nothing else ---
section src/big.py > "$work/py.txt"
grep -qE '^ *200 \| def target\(a\):' "$work/py.txt" \
  && ok "python: keeps the enclosing def line with its real line number" \
  || bad "python: enclosing def line missing"
grep -qE "^ *250 \| +return 'TARGET_END'" "$work/py.txt" \
  && ok "python: keeps the enclosing function's last line" \
  || bad "python: function end missing"
grep -qE '^ *160 \| x_160' "$work/py.txt" \
  && bad "python: sent code outside the function (a fixed window, not the function)" \
  || ok "python: leaves out code outside the function"
grep -qE '^ *199 \| ' "$work/py.txt" \
  && bad "python: sent the line before the function" || ok "python: starts at the function"

# --- TS: brace matching that ignores braces in strings and comments --------
section src/big.ts > "$work/ts.txt"
grep -qE '^ *200 \| function target\(a\) \{' "$work/ts.txt" \
  && ok "ts: keeps the enclosing function header" || bad "ts: function header missing"
grep -qE '^ *250 \| \}$' "$work/ts.txt" \
  && ok "ts: keeps the function's closing brace" || bad "ts: closing brace missing"
grep -qE '^ *160 \| ' "$work/ts.txt" \
  && bad "ts: sent code outside the function" || ok "ts: leaves out code outside the function"
grep -qE '^ *251 \| ' "$work/ts.txt" \
  && bad "ts: a brace in a string or comment ended the function late" \
  || ok "ts: braces in strings and comments do not move the end"

# A template string over several lines is one string: braces and "function"
# inside it are not scopes (Codex review, round 3).
{
  for i in $(seq 1 99); do printf 'const c%s = %s;\n' "$i" "$i"; done
  printf 'function realOuter(a) {\n'                       # 100
  printf '  const sql = `\n'                                # 101
  for i in $(seq 102 109); do printf '    function fake%s() { return 1 }\n' "$i"; done
  printf '  `;\n'                                           # 110
  for i in $(seq 111 159); do printf '  const w%s = a + %s;\n' "$i" "$i"; done
  printf '}\n'                                              # 160
  for i in $(seq 161 400); do printf 'const d%s = %s;\n' "$i" "$i"; done
} > "$head/src/tmpl.ts"
cat > "$work/tmpl.diff" <<'DIFF'
diff --git a/src/tmpl.ts b/src/tmpl.ts
--- a/src/tmpl.ts
+++ b/src/tmpl.ts
@@ -105 +105 @@
-    function fake105() { return 0 }
+    function fake105() { return 1 }
DIFF
"$PY" "$helper" trim --diff "$work/tmpl.diff" --head "$head" > "$work/tmpl.txt" 2>&1
grep -q 'lines 100-160' "$work/tmpl.txt" \
  && ok "a multi-line template string does not open fake scopes" \
  || bad "template string scopes leaked: $(head -1 "$work/tmpl.txt")"

# --- other files: a fixed +-80 window, overlapping ranges merged ------------
section db/big.sql > "$work/sql.txt"
grep -q 'lines 120-310' "$work/sql.txt" \
  && ok "sql: two nearby hunks merge into one window (120-310)" \
  || bad "sql: windows not merged: $(head -1 "$work/sql.txt")"
grep -qE '^ *120 \| SELECT 120;' "$work/sql.txt" && grep -qE '^ *310 \| SELECT 310;' "$work/sql.txt" \
  && ok "sql: window edges carry their real line numbers" || bad "sql: window edges missing"
grep -qE '^ *(119|311) \| ' "$work/sql.txt" \
  && bad "sql: window reaches past +-80 lines" || ok "sql: window stops at +-80 lines"

# A gap of a few lines between two ranges costs about what it hides: show it.
for i in $(seq 1 400); do printf 'GAP %s;\n' "$i"; done > "$head/db/gap.sql"
cat > "$work/gap.diff" <<'DIFF'
diff --git a/db/gap.sql b/db/gap.sql
--- a/db/gap.sql
+++ b/db/gap.sql
@@ -100 +100 @@
-GAP 0;
+GAP 100;
@@ -265 +265 @@
-GAP 0;
+GAP 265;
DIFF
"$PY" "$helper" trim --diff "$work/gap.diff" --head "$head" > "$work/gap.txt" 2>&1
grep -q 'lines 20-345' "$work/gap.txt" \
  && ok "ranges a few lines apart are shown as one" \
  || bad "a small gap was left between ranges: $(head -1 "$work/gap.txt")"

# --- a small file goes whole ------------------------------------------------
section src/small.txt > "$work/small.txt"
grep -qE '^ *1 \| small line 1$' "$work/small.txt" && grep -qE '^ *50 \| small line 50$' "$work/small.txt" \
  && ok "small file is sent whole" || bad "small file was trimmed"
grep -q 'whole file' "$work/small.txt" && ok "small file is labelled whole" || bad "small file not labelled whole"

# --- an added file is already whole in the diff, so it is not sent twice ----
n=$(grep -c 'NEW_FILE_MARKER' "$work/ctx.txt")
[ "$n" -eq 0 ] && ok "added file's content is not repeated in the context" \
  || bad "added file's content repeated ($n times)"
section src/added.py | grep -q 'new file' \
  && ok "added file is named as new in the context" || bad "added file not named in the context"

# --- determinism: the same input gives the same bytes ------------------------
"$PY" "$helper" trim --diff "$work/change.diff" --head "$head" > "$work/ctx2.txt" 2>/dev/null
cmp -s "$work/ctx.txt" "$work/ctx2.txt" && ok "trim is deterministic" || bad "trim output differs between runs"

# --- a Python file that does not parse falls back to the window -------------
{
  for i in $(seq 1 399); do printf 'z_%s = %s\n' "$i" "$i"; done
  printf 'def broken(:\n'
} > "$head/src/broken.py"
cat > "$work/broken.diff" <<'DIFF'
diff --git a/src/broken.py b/src/broken.py
--- a/src/broken.py
+++ b/src/broken.py
@@ -200 +200 @@
-z_200 = 0
+z_200 = 200
DIFF
"$PY" "$helper" trim --diff "$work/broken.diff" --head "$head" > "$work/broken.txt" 2>&1
grep -q 'lines 120-280' "$work/broken.txt" \
  && ok "unparseable python falls back to the +-80 window" \
  || bad "unparseable python did not fall back: $(head -c 300 "$work/broken.txt")"

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'gemini-sidecar-context: ALL PASS\n'; exit 0
else
  printf 'gemini-sidecar-context: %d FAILURE(S)\n' "$fails"; exit 1
fi
