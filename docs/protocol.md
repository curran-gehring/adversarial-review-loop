# The review-loop protocol

The pipeline is a single rule with a backstop:

> **No change reaches `main` until an independent adversarial reviewer
> returns `VERDICT: APPROVE`.**

The author of the change is one model. The reviewer is a **different** model, so
it reviews with a fully independent chain-of-thought — it doesn't share the
author's blind spots. The default routing is opposite-model:

- Claude primary → Codex fan-out.
- Codex primary → Claude fan-out.

```
  ┌────────────┐     diff      ┌──────────────────────────────┐
  │  author    │ ────────────▶ │ opposite-model fan-out        │
  │            │               │  correctness │ data │ ui     │
  └────────────┘               └──────────────┬───────────────┘
        ▲                                      │
        │  REJECT — fix & re-run               │  3 × VERDICT lines
        │                                      ▼
        │                         APPROVE iff ALL THREE approve
        │                                      │
        └──────────────────────────────────────┤
                                                ▼  APPROVE
                                          git push → main
                                          (pre-push gate verifies)
```

## Why fan out into 3 lenses

A single broad reviewer over a diff wanders into unrelated files and takes
30–45 min. Three **scoped** workers, each told to read *only* the files the diff
touches, are faster and catch more because each has one job:

- **correctness** — logic/ordering bugs, boundaries, races, threading/async,
  lifecycle, null/crash paths, leaks and reference cycles, error handling.
- **data** — SQL & schema, migrations, sync/record round-trips,
  serialization/parsing, units & coordinate math, set/index/dedupe logic.
- **ui** — view/component state, list/key identity, framework/API validity for
  the target platform, reuse/duplication, no regressions to unrelated surfaces.

The lens prompts live in `lenses.sh`, shared by every backend.

## Repository review rules

The lens prompts are general. What a repository has already learned, such as a
read that must run in autocommit or a host its tests must never load, goes in
`REVIEW-RULES.md` at the repo root, and every backend sends the sections that
apply to the diff:

```markdown
# Review rules (this preamble is for people and is never sent)

## Postgres reads
paths: backend/*.py *.sql

- Every read connection runs in autocommit. An open read transaction blocks
  the minute writer.
```

- Each `## ` section starts with a `paths:` line of shell patterns, matched
  against the repo-relative paths the diff touches (old and new names). `*`
  matches across `/`, and `paths: *` applies to every diff. `### ` headings stay
  inside their section.
- A section is sent when any pattern matches any changed path, after the
  caller's context, with an instruction to REJECT a change that breaks a rule
  within the lens's scope.
- The selected sections are capped at `ARL_RULES_MAX_BYTES` (default 12000),
  since codex takes its prompt on argv. A section without a `paths:` line, an
  empty `paths:` line, or a selection over the cap fails the review instead of
  being skipped.
- Rules are read from `repo_dir`. Pass a checkout at the merge base, as the
  protocol already requires, so a diff is judged by the rules it was written
  against rather than ones it rewrites. `review-gate.sh` reads the file from the
  base commit itself; `ARL_RULES_FILE` names a different file.

Write a rule when a defect has shipped or been caught once and a reviewer could
have seen it in the diff. State what must hold and why; one example of the
wrong form helps more than a paragraph of explanation.

## The aggregation rule

Each lens ends its log with exactly one line:

```
VERDICT: APPROVE
```
or
```
VERDICT: REJECT -- <one-line reason>
```

**Aggregate: APPROVE iff all three say APPROVE; REJECT if any one does.** Collect
the union of findings from the rejecting lenses. Then emit a single final
`VERDICT:` line (this is what the pre-push gate keys on).

With the Gemini sidecar (on by default for personal repos, see the README), a REJECT
Gemini wrote is appended as the last `VERDICT:` line of the data and ui logs, so it
counts here like any lens. When agy fails to run, the sidecar adds nothing and the
three lenses decide alone.

## The loop

1. Produce the diff: `git diff main...HEAD > /tmp/review.diff`.
2. Run the fan-out against it.
3. Read the three lens logs; aggregate.
4. **REJECT** → fix the blockers, regenerate the diff, run the fan-out again.
   Repeat. Don't argue with a rejection — either fix it, or explain to the user
   why the reviewer is wrong and ask for guidance.
5. **APPROVE** → push to `main`.

## Operational notes (learned the hard way)

- **One diff at a time.** A ChatGPT-subscription Codex contends badly with more
  than ~3 concurrent workers, so parallelize the *3 lenses of one diff*, not
  multiple diffs at once.
- **Re-run a stalled lens solo.** If a lens dies on a transient
  `ERROR: Reconnecting...` or returns the banner with no response, re-run that
  one lens by itself rather than blocking the whole review.
- **Keep the reviewer independent.** Don't substitute author-family subagents for
  the opposite-model fan-out — same model family means shared blind spots, which
  defeats the point.
- **Claude fan-out is subscription-only.** When Codex is primary,
  `claude-fanout-review.sh` uses `claude -p` on the Claude Code subscription. It
  must never pass `--bare`, must never set `ANTHROPIC_API_KEY`, and must scrub
  inherited `ANTHROPIC_API_KEY` from reviewer subprocesses.
- **APPROVE is not "it compiles".** Codex reviews read-only and can't build your
  project. If a green build matters, gate it separately in CI; treat a red build
  like a REJECT.

## Two ways to run the reviewer

- **MCP (no shell needed):** the async wrapper in `mcp/` exposes
  `codex_review_start` / `codex_review_poll`, so a sandboxed Claude client with
  no shell can still drive a review. Long reviews survive the tool-call timeout.
- **Shell (`fanout-review.sh` directly):** when a shell is available,
  `fanout-review.sh` is the fastest path. It auto-routes from the primary model,
  or accepts `ARL_PRIMARY_MODEL=claude|codex`. Pipe the diff to stdin; read the
  lens logs.

## Enforcement is coder-agnostic (receipts)

Both ends of the loop are pluggable — the reviewer (which model reviews) **and**
the coder (which tool, agent, or human writes the code). The reviewer is
swappable because the only contract is the `VERDICT:` line. The **coder** is
swappable because enforcement never reads the author's harness; it checks a
**receipt**:

- `review-gate.sh` runs the fan-out, and on a unanimous APPROVE writes
  `$GIT_DIR/adversarial-review/<sha>` (first line `APPROVE`) for the current
  `HEAD`.
- The pre-push gate `hooks/pre-push-review-gate.sh` lets a push to the protected
  branch through **only** if the commit being pushed has such a receipt.

Because the receipt is keyed to the commit SHA, amending or adding commits after
a review invalidates it — you review exactly what you push. The receipt lives
under `$GIT_DIR` (never committed); the gate is a local guardrail, not a
cryptographic boundary (`ARL_SKIP_REVIEW=1` bypasses it deliberately).

**Producing a receipt** — every coder uses the same command:

| Coder | How the receipt gets written |
|---|---|
| Claude Code / Cursor / Aider / Codex-as-coder / any agent / a human | run `review-gate.sh <base>` before pushing (Claude Code can run it in-session as its review step). |

`hooks/require-review.py` is an optional Claude-Code-only *transcript gate*: a
PreToolUse hook that blocks a push when the session shows no APPROVE review. It
does **not** write receipts — a transcript APPROVE can't be soundly bound to the
current commit (you might amend after the review), and certifying that as a
receipt would let unreviewed content through. Pair it with `setup.sh --no-review`
if you want transcript-based gating instead of the receipt gate.

See [`install.md`](install.md) for wiring.
