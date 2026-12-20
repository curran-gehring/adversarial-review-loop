#!/usr/bin/env bash
# Pins gate.sh's routing: which runner each ARL_GATE mode reaches, and with what
# panel. This logic used to live only in an untracked ~/fanout-review.sh on the
# mac-mini, so Windows had no gate at all and the two hosts could not drift
# toward each other even in principle.
#
# gate.sh resolves its runners relative to its own location, so the whole thing
# is exercised by copying it next to stub runners.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
gate_src="$here/../gate.sh"
fails=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fails=$((fails + 1)); }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

[ -f "$gate_src" ] || { echo "  FAIL gate.sh does not exist"; echo; echo "gate: 1 FAILURE(S)"; exit 1; }

sandbox="$work/bin"
mkdir -p "$sandbox"
cp "$gate_src" "$sandbox/gate.sh"
chmod +x "$sandbox/gate.sh"

# Stub runners record which one ran, with what panel and what arguments.
for runner in panel-review.sh fanout-review.sh; do
  cat > "$sandbox/$runner" <<STUB
#!/usr/bin/env bash
printf '%s|panel=%s|args=%s\n' "$runner" "\${ARL_PANEL:-<unset>}" "\$*" >> "\$ARL_TEST_CALLS"
STUB
  chmod +x "$sandbox/$runner"
done

export ARL_TEST_CALLS="$work/calls.txt"
# Every run gets its own HOME: a real ~/.arl-nocodex on the host must not reroute these tests.
mkdir -p "$work/home" "$work/switched"
: > "$work/switched/.arl-nocodex"
: > "$ARL_TEST_CALLS"
printf 'diff --git a/x b/x\n' > "$work/d.diff"

run_gate() { : > "$ARL_TEST_CALLS"; env -u ARL_PANEL -u ARL_GATE -u ARL_CLAUDE_MODEL -u ARL_CODEX_MODEL -u ARL_OPENROUTER_MODEL -u ARL_GEMINI_MODEL -u CODEX_SHELL -u CODEX_THREAD_ID -u CODEX_CI HOME="$work/home" ARL_PRIMARY_MODEL=claude "$@" "$sandbox/gate.sh" "$work/d.diff" "$work/out" "ctx"; }

# --- default: Gemini 4 Neon on data only (Curran 2026-12-19); ui on the correctness reviewer ----
run_gate ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
calls="$(cat "$ARL_TEST_CALLS")"
case "$calls" in
  panel-review.sh*) ok "default routes to the panel runner" ;;
  *) bad "default did not route to panel-review.sh (got: $calls)" ;;
esac
case "$calls" in
  *correctness=codex:gpt-6.1-sol,*) ok "default runs correctness on codex gpt-6.1-sol" ;;
  *) bad "default lost the codex correctness lens" ;;
esac
case "$calls" in
  *data=gemini:gemini-4-neon-high,ui=codex:gpt-6.1-sol*) ok "default runs data on Gemini 4 Neon High and ui on codex" ;;
  *) bad "default did not put data on Gemini and ui on codex (got: $calls)" ;;
esac
run_gate ARL_GEMINI_MODEL=gemini-4-hydrogen-high ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *data=gemini:gemini-4-hydrogen-high,ui=codex:gpt-6.1-sol*) ok "ARL_GEMINI_MODEL changes the Gemini lens" ;;
  *) bad "ARL_GEMINI_MODEL was ignored by the default panel" ;;
esac

# A codex author's ui lens goes to Claude with its correctness lens: codex never reviews codex.
run_gate ARL_PRIMARY_MODEL=codex ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *"correctness=claude:sonnet,data=gemini:gemini-4-neon-high,ui=claude:sonnet"*) ok "a codex author's ui lens is Claude's" ;;
  *) bad "a codex author's ui lens is not Claude's (got: $(cat "$ARL_TEST_CALLS"))" ;;
esac

# Author routing and escalation must affect the actual mixed panel.
for spec in \
  'ARL_PRIMARY_MODEL=codex|correctness=claude:sonnet' \
  'CODEX_THREAD_ID=test|correctness=claude:sonnet'; do
  setting="${spec%%|*}"; expected="${spec#*|}"
  run_gate ARL_PRIMARY_MODEL= "$setting" >/dev/null 2>&1
  case "$(cat "$ARL_TEST_CALLS")" in
    *"$expected"*) ok "routes $setting to Sonnet" ;;
    *) bad "wrong author routing for $setting" ;;
  esac
done
run_gate ARL_PRIMARY_MODEL=codex ARL_CLAUDE_MODEL=claude-opus-5 >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=claude:claude-opus-5,data=gemini:*) ok "Codex escalation uses Opus on correctness" ;;
  *) bad "Codex escalation ignored" ;;
esac
run_gate CODEX_THREAD_ID=test ARL_PRIMARY_MODEL=claude ARL_CODEX_MODEL=gpt-5.6-sol ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=codex:gpt-5.6-sol,data=gemini:*) ok "explicit Claude author overrides detection and escalation uses Sol" ;;
  *) bad "Claude escalation ignored" ;;
esac

# --- personal repos: the same two-family panel as the org's (Curran 2026-12-19) --
# Personal repos ran codex on all three lenses from 2026-12-17 to 2026-12-19,
# while Gemini was unreliable. Gemini works again, and on its first run back it
# caught two defects that three codex lenses had approved, so every repo now gets
# codex on correctness and Gemini on data and UI.
repo_with_origin() {   # repo_with_origin <dir> <url>
  mkdir -p "$1" && git -C "$1" init -q && git -C "$1" remote add origin "$2"
}
repo_with_origin "$work/personal-ssh" "git@github.com:curran-gehring/FirstWord.git"
repo_with_origin "$work/org" "git@github.com:tuckermilling/tucker_bi.git"
mixed='correctness=codex:gpt-6.1-sol,data=gemini:gemini-4-neon-high,ui=codex:gpt-6.1-sol'
for dir in personal-ssh org; do
  run_gate ARL_DEFAULT_REPO="$work/$dir" >/dev/null 2>&1
  case "$(cat "$ARL_TEST_CALLS")" in
    panel-review.sh*"panel=$mixed|"*) ok "$dir runs the mixed panel" ;;
    *) bad "$dir did not get the mixed panel (got: $(cat "$ARL_TEST_CALLS"))" ;;
  esac
done
run_gate ARL_DEFAULT_REPO="$work" ARL_REPO_OWNER=curran-gehring >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *"panel=$mixed|"*) ok "a personal owner named for an archive extract keeps the mixed panel" ;;
  *) bad "ARL_REPO_OWNER=curran-gehring changed the panel" ;;
esac
# A codex author still gets a Claude correctness lens: codex reviewing codex is the blind spot.
run_gate ARL_PRIMARY_MODEL=codex ARL_DEFAULT_REPO="$work/personal-ssh" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=claude:sonnet,data=gemini:*) ok "a codex author on a personal repo keeps the mixed panel" ;;
  *) bad "a codex author on a personal repo was reviewed by codex alone" ;;
esac
# The escape hatches still win.
run_gate ARL_DEFAULT_REPO="$work/personal-ssh" ARL_PANEL='correctness=claude:x' >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *"panel=correctness=claude:x|"*) ok "an explicit ARL_PANEL wins on a personal repo" ;;
  *) bad "the personal panel overrode an explicit ARL_PANEL" ;;
esac
run_gate HOME="$work/switched" ARL_DEFAULT_REPO="$work/personal-ssh" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=openrouter:openai/gpt-6.1-sol,*) ok "~/.arl-nocodex still switches a personal repo off codex" ;;
  *) bad "~/.arl-nocodex was ignored on a personal repo" ;;
esac

# --- nocodex: the fallback, no ChatGPT subscription required ---------------
# This is what to use while the Codex subscription is out of usage, so it must
# keep two model families rather than collapsing onto one.
run_gate ARL_GATE=nocodex ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
calls="$(cat "$ARL_TEST_CALLS")"
case "$calls" in
  *codex:*) bad "nocodex still routed a lens to codex" ;;
  *) ok "nocodex uses no codex lens" ;;
esac
case "$calls" in
  *correctness=openrouter:openai/gpt-6.1-sol*) ok "nocodex keeps correctness on sol over OpenRouter" ;;
  *) bad "nocodex did not put correctness on sol" ;;
esac
case "$calls" in
  *data=openrouter:*ui=openrouter:*) ok "nocodex runs the remaining lenses over OpenRouter" ;;
  *) bad "nocodex did not route data/ui to OpenRouter" ;;
esac

# --- ~/.arl-nocodex: the same fallback as a machine-wide switch ------------
# Agents already running cannot be handed a new env var; a file in HOME reaches
# their next gate run.
run_gate HOME="$work/switched" ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=openrouter:openai/gpt-6.1-sol,data=openrouter:*) ok "~/.arl-nocodex switches the default panel to nocodex" ;;
  *) bad "~/.arl-nocodex was ignored" ;;
esac
run_gate HOME="$work/switched" ARL_GATE=single ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  fanout-review.sh*) ok "an explicit ARL_GATE wins over ~/.arl-nocodex" ;;
  *) bad "~/.arl-nocodex overrode an explicit ARL_GATE" ;;
esac
run_gate ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *codex:*) ok "without ~/.arl-nocodex the default panel keeps codex" ;;
  *) bad "the default panel lost codex without the switch file" ;;
esac

run_gate HOME="$work/switched" ARL_PANEL='correctness=codex:solo-model' ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=codex:solo-model*) ok "an explicit ARL_PANEL wins over ~/.arl-nocodex" ;;
  *) bad "~/.arl-nocodex overrode an explicit ARL_PANEL" ;;
esac
# With no HOME at all (set -u), the gate must still reach its runner rather
# than die before the runner clears a previous run's verdict.
: > "$ARL_TEST_CALLS"
env -u HOME -u ARL_PANEL -u ARL_GATE ARL_PRIMARY_MODEL=claude ARL_DEFAULT_REPO="$work" \
  "$sandbox/gate.sh" "$work/d.diff" "$work/out" "ctx" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  panel-review.sh*) ok "an unset HOME still reaches the panel runner" ;;
  *) bad "an unset HOME stopped the gate before its runner" ;;
esac

# --- single: one model, all three lenses -----------------------------------
run_gate ARL_GATE=single ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  fanout-review.sh*) ok "single routes to the codex fan-out runner" ;;
  *) bad "single did not route to fanout-review.sh" ;;
esac

# --- an explicit ARL_PANEL wins over the mode defaults ---------------------
run_gate ARL_PANEL="correctness=claude:x,data=claude:y,ui=claude:z" ARL_DEFAULT_REPO="$work" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *correctness=claude:x*) ok "an explicit ARL_PANEL is respected" ;;
  *) bad "an explicit ARL_PANEL was overridden" ;;
esac

# --- repo_dir defaulting ---------------------------------------------------
# The host default is the ONLY thing that differs between machines; everything
# above it is shared, which is the point of moving this into the repo.
run_gate ARL_DEFAULT_REPO="/host/default/repo" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *"/host/default/repo"*) ok "falls back to ARL_DEFAULT_REPO when no repo_dir is given" ;;
  *) bad "ignored ARL_DEFAULT_REPO" ;;
esac

run_gate ARL_DEFAULT_REPO="/host/default/repo" >/dev/null 2>&1 # 4th arg absent above
: > "$ARL_TEST_CALLS"
env ARL_DEFAULT_REPO="/host/default/repo" "$sandbox/gate.sh" \
  "$work/d.diff" "$work/out" "ctx" "/explicit/repo" >/dev/null 2>&1
case "$(cat "$ARL_TEST_CALLS")" in
  *"/explicit/repo"*) ok "an explicit repo_dir overrides the host default" ;;
  *) bad "explicit repo_dir was ignored" ;;
esac

printf '\n'
if [ "$fails" -eq 0 ]; then
  printf 'gate: ALL PASS\n'; exit 0
else
  printf 'gate: %d FAILURE(S)\n' "$fails"; exit 1
fi
