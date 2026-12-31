<h1 align="center">adversarial-review-loop</h1>

<p align="center">
  <strong>Nothing reaches <code>main</code> until an <em>independent</em> reviewer adversarially checks it and returns <code>APPROVE</code>.</strong>
</p>

<p align="center">
  <img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue.svg">
  <img alt="Author: pluggable" src="https://img.shields.io/badge/author-pluggable-6f42c1.svg">
  <img alt="Reviewer: pluggable" src="https://img.shields.io/badge/reviewer-pluggable-6f42c1.svg">
  <img alt="Philosophy: quality over quantity" src="https://img.shields.io/badge/philosophy-quality%20%3E%20quantity-2ea44f.svg">
</p>

```
  ┌─────────────────┐    diff     ┌────────────────────────────────┐
  │     author      │ ──────────▶ │  independent reviewer (fan-out) │
  │ (any tool/human)│             │   correctness │ data │ ui       │
  └─────────────────┘             └───────────────┬────────────────┘
        ▲                                          │ 3 × VERDICT lines
        │  REJECT → fix & re-run                   ▼
        │                             APPROVE iff ALL THREE approve
        └──────────────────────────────────────────┤
                                                    ▼  APPROVE
                                              git push → main
                                              (pre-push gate verifies)
```

There are two roles, and **both are pluggable**:

- **author** — whatever writes the change: an agent (Claude Code, Cursor, Aider,
  a Codex coder), or a human in an editor.
- **reviewer** — a *different* model that adversarially reviews the diff and emits
  a `VERDICT:` line.

The repo doesn't care which tools fill those roles. It enforces the *loop* — an
independent APPROVE before anything lands on `main` — not a particular vendor on
either side. The default fan-out uses the opposite model family from the primary
coder: Claude-primary work routes to Codex reviewers; Codex-primary work routes
to Claude reviewers.

---

## This is not a "10× your output" hack

Most AI-coding tools and templates sell you **speed**: more code, more PRs, more
velocity, "ship 10× faster." This one sells the opposite, on purpose.

Here an independent reviewer has to find **nothing wrong** before anything lands on
`main`. That makes building **slower** — there's a review gate and a
fix-until-approved loop standing between you and every merge. You will write less
code per day.

What you get back:

- **Correctness at "done."** When a change merges, it has survived a reviewer that
  doesn't share the author's blind spots, scoped across correctness, data, and
  UI. "Done" means done — not "done pending the bugs we find next week."
- **Far less time spent fixing.** The cheapest bug is the one that never reaches
  `main`. Time you'd have spent debugging in production is spent up front, once,
  by a reviewer — and most of it never becomes your problem.
- **Less throwaway.** Fewer revert-and-retry cycles. The code you write tends to
  be the code that stays.

The leverage isn't a clever prompt or a faster model. It's **two independent
models**: the one that *writes* a change can't see its own mistakes; a model from
a *different* family, reviewing with an independent chain-of-thought, can. The
real measure isn't lines per hour — it's **how little of your week goes to
fixing what already shipped**.

> Quality over quantity. Slower to build, sturdier when built.

## How it enforces the loop (and why that makes it agnostic)

Enforcement is a **git pre-push gate** that checks for a per-commit APPROVE
**receipt** — it never inspects the author's editor or transcript. That's the
whole reason the author side is pluggable:

1. The author writes a change (any tool, any human).
2. `review-gate.sh` reviews the exact commit, and on a unanimous APPROVE writes a
   receipt bound to that commit SHA.
3. `git push` to `main` is allowed only if the pushed commit has a valid receipt.

Swap either side freely:

- **Swap the author** — nothing to configure. Whatever produced the commit, run
  `review-gate.sh <base>` before pushing. (Claude Code can also use the optional
  `require-review.py` transcript gate as an in-session backstop.)
- **Swap the reviewer** — the only contract is "a different model that ends its
  review with `VERDICT: APPROVE` / `VERDICT: REJECT — <reason>`." Point
  `fanout-review.sh` at a different CLI, or add an MCP adapter alongside `mcp/`.

Because the receipt is bound to the reviewed commit (and its base), amending or
adding commits after a review invalidates it — you review exactly what you push.

## Quickstart

> Uses the model-aware default: set `ARL_PRIMARY_MODEL=claude` for Codex
> reviewers, or `ARL_PRIMARY_MODEL=codex` for Claude reviewers.

```sh
# 1. Bring up a reviewer. Reference: the Codex CLI (a ChatGPT account is fine).
npm install -g @openai/codex && codex login
echo hi | codex exec -s read-only --skip-git-repo-check "reply exactly: VERDICT: APPROVE"

# 2. Get the toolkit and install the gates into a repo you want protected
#    (descendant guard + author-agnostic review-receipt gate).
git clone https://github.com/curran-gehring/adversarial-review-loop
adversarial-review-loop/setup.sh <your-repo>

# 3. Author with ANYTHING. Before pushing, record a review of your change:
cd <your-repo>
ARL_REVIEW_HOST=<host-where-the-reviewer-runs> /path/to/adversarial-review-loop/review-gate.sh main
#   all three lenses APPROVE → receipt written → git push   (the gate lets it through)
#   any REJECT               → read the lens logs, fix, re-run. Repeat.
```

Full setup (the optional MCP wrapper for agent authors, the remote/SSH shape,
troubleshooting): **[`docs/install.md`](docs/install.md)** · The protocol and its
rationale: **[`docs/protocol.md`](docs/protocol.md)**.

## Reference setup: opposite-model reviewers

The configuration this repo ships with and uses on itself:

- **Claude primary:** reviewers are Codex (`@openai/codex`) in a 3-lens fan-out.
  Codex runs on the ChatGPT subscription path, without the user's Codex config, MCP
  servers, plugins or hooks; see [Codex reviewer limits](#codex-reviewer-limits).
- **Codex primary:** reviewers are Claude (`claude -p`) in a 3-lens fan-out.
  Claude runs only on the Claude Code subscription path. The fan-out never passes
  `--bare`, never sets `ANTHROPIC_API_KEY`, and scrubs any inherited
  `ANTHROPIC_API_KEY` from reviewer subprocesses. Each Claude reviewer may only read
  and search the repo copy it runs in (`--tools "Read,Grep,Glob"`,
  `--permission-mode dontAsk`, `--strict-mcp-config`, `--setting-sources ""`, hooks
  and slash commands off); see [Claude reviewer limits](#claude-reviewer-limits).

Every component is replaceable: a human author needs only `review-gate.sh`; a
different reviewer needs only to honor the `VERDICT:` contract.

## What's in the box

| Path | What it is |
|---|---|
| `review-gate.sh` | **Author-agnostic runner.** Reviews `HEAD` vs base with the fan-out and, on a unanimous APPROVE, writes a per-commit receipt. Any author runs this, then pushes. |
| `fanout-review.sh` | Model-aware 3-lens parallel review (correctness / data / ui). Claude primary → Codex fan-out; Codex primary → Claude fan-out. APPROVE iff all three approve. |
| `openrouter-fanout-review.sh` | Same 3 lenses against any OpenRouter-hosted model, for a reviewer outside both the Claude and Codex families. Select with `ARL_FANOUT_BACKEND=openrouter`; requires `OPENROUTER_API_KEY` (or `ARL_PROXY_TOKEN` behind the review proxy, see `openrouter-proxy/`) and `ARL_OPENROUTER_MODEL` (exact slug, no default). Inlines touched-file contents since HTTP cannot read the repo. Fails closed on transport error, non-200, unparseable body, or a missing `VERDICT:` line. |
| `gemini-fanout-review.sh` | Same 3 lenses on Gemini via the Antigravity CLI (`agy`), billed to the Google AI Pro/Ultra subscription rather than per token. Select with `ARL_FANOUT_BACKEND=gemini`; tune with `ARL_GEMINI_MODEL` (default `gemini-4-neon-high`; `agy models` lists ids). Sends the prompt as stream-json on **stdin**, never argv — `agy -p` takes its prompt as an argument and Windows caps a command line near 32 KB. Inlines touched-file contents, and starts agy through `agy_run.py` in an empty workspace, so a lens has nothing to read and a tool use stops it. Fails closed on non-zero exit, a non-`SUCCESS` result status, or a missing `VERDICT:` line. Note: `gemini` (Gemini CLI) itself is **not** usable here — Google cut individual plans off on 2026-06-18 and it now answers OAuth with `IneligibleTierError`/`UNSUPPORTED_CLIENT`. |
| `gemini-sidecar.sh` | **Low-usage Gemini reviewer**, run by `panel-review.sh` beside the normal panel: on by default for `curran-gehring` repos (`ARL_GEMINI_SIDECAR_OWNERS`), off for the org's, `ARL_GEMINI_SIDECAR=0/1` wins. One agy call covers the data and ui briefs, starting from trimmed context, with read and search over a curated copy of the repo, and only for data-risk paths. Its REJECT counts; agy failing to run does not. See [the section below](#gemini-sidecar). `gemini_sidecar.py` is its deterministic helper: the trimming, the curated copy and the request. |
| `agy_run.py` | **The one way any Gemini reviewer starts agy.** Starts it with the settings proven to refuse writes, commands, URL fetches and MCP, plus read denies for known secret folders, and watches the event stream live: a read outside the workspace, any other tool that ran, a subagent, settings that did not take, or more than 15 lookups kills agy and discards the run. |
| `review_delta.py` | **Delta re-reviews** for every family, run by `panel-review.sh` with `ARL_DELTA=1`: plans each lens FULL (and why) or DELTA, builds the change since its last review and a copy of repo_dir at the previous head, then checks earlier findings were confirmed fixed and saves each lens's review chain. See [Delta re-reviews](#delta-re-reviews). |
| `gate.sh` | **The gate's entry point.** Picks the panel and the runner, then hands off. `ARL_GATE=panel` (default) puts every lens on the family opposite the author (see below); `nocodex` drops to an all-OpenRouter panel that keeps two model families, for when the ChatGPT subscription is out of usage (an empty `~/.arl-nocodex` turns it on for every gate run on that machine, including agents already running, unless `ARL_GATE` or `ARL_PANEL` is set; it costs OpenRouter credit, so delete the file once codex is back); `single` puts all three lenses on one model, picked to be a *different* family from the author (Claude author → codex reviewer, codex author → Claude reviewer); `ARL_FORCE_CODEX_FANOUT=1` pins codex. The only per-host difference is the default repo_dir, supplied as `ARL_DEFAULT_REPO` by a thin `~/fanout-review.sh` shim, so both machines run identical gate logic. |
| `lenses.sh` | Shared correctness/data/ui lens prompts + VERDICT rules, **and the shared safety preamble** (`arl_abs`, `arl_pick_python`), sourced by every backend so neither the wording nor the argument handling can drift between them. `arl_abs` makes the diff and out-prefix absolute before any backend cds to the repo — a relative diff read after that cd yields an EMPTY review that a model can APPROVE. `arl_pick_python` picks an interpreter that actually *runs*, since Windows' `python3` is an App Execution Alias that resolves and then fails to launch. `arl_with_repo_rules` adds the sections of the repo's `REVIEW-RULES.md` that match the diff's paths to every lens prompt (format in `docs/protocol.md`). |
| `claude-fanout-review.sh` | Subscription-only Claude reviewer fan-out used when Codex is the primary coder. Scrubs `ANTHROPIC_API_KEY` and never uses `--bare`. |
| `mcp/` | `codex-review-mcp` — an **async** MCP wrapper around `codex exec` (the reference reviewer adapter). Start→poll so long reviews survive the tool-call timeout; ChatGPT-account safe; surfaces the reviewer's real errors. |
| `hooks/pre-push` | The pre-push **dispatcher** installed by `setup.sh` — runs both gates below. |
| `hooks/pre-push-main-guard.sh` | Git pre-push gate: refuses pushes to `main` that aren't descendants of `origin/main`. |
| `hooks/pre-push-review-gate.sh` | Git pre-push gate (**author-agnostic**): refuses pushes to `main` without a valid APPROVE receipt for the pushed commit — enforces the loop for *any* author. |
| `hooks/require-review.py` | Optional **Claude Code transcript gate**: a PreToolUse hook that blocks a push when the session shows no APPROVE review. It does *not* write receipts — pair it with `setup.sh --no-review`, or just run `review-gate.sh`. |
| `setup.sh` | Installs the gates into a repo (honors `core.hooksPath`; `--no-review` for the guard only). |
| `docs/protocol.md` | The protocol: the two pluggable roles, why fan out, repository review rules, the aggregation rule, the loop, operational gotchas. |
| `docs/install.md` | **Full step-by-step setup** — prerequisites, MCP registration (local & remote), gates, the fan-out, and a copy-pasteable end-to-end walkthrough. |
| `examples/CLAUDE.md.example` | A drop-in review convention for a Claude Code author's `CLAUDE.md`. |

## Scope

This is the **review loop**, not a deployment system. It ends at the gated
`git push` to `main`; wire your own build/ship to trigger after that. The one
guarantee it makes: nothing lands on `main` without an independent APPROVE.

## License

MIT — see [LICENSE](LICENSE).


## Host panel policy (updated 2026-12-23)

Invoke `gate.sh` (or the host `~/fanout-review.sh` shim), passing the diff,
a unique output prefix, context, and repository directory. Its default panel is:

| Author, any repo | Correctness, data and UI |
| --- | --- |
| Claude | `codex:gpt-6.1-sol` |
| Codex/GPT | `claude:sonnet` |

Gemini left the default panel on 2026-12-23 because its agy quota kept running out.
The numbered checks in the data and ui briefs (`lenses.sh`) are the defects it caught
and Codex approved; [docs/gemini-blind-spots.md](docs/gemini-blind-spots.md) has the
study. The numbered checks in the correctness brief are the defects Codex caught and
Claude approved, and the reverse; [docs/reviewer-blind-spots.md](docs/reviewer-blind-spots.md)
has that study. To add a Gemini lens to one review, name it in `ARL_PANEL`, or run the
low-usage Gemini sidecar (below) with `ARL_GEMINI_SIDECAR=1`.

Set `ARL_PRIMARY_MODEL=claude` or `codex` explicitly. Otherwise the gate detects
Codex environment markers and falls back to Claude authorship. `ARL_CODEX_MODEL`
(default `gpt-6.1-sol`) sets every codex lens; `ARL_CLAUDE_MODEL=claude-opus-5`
escalates the review of a Codex-authored change. An explicit `ARL_PANEL`
takes precedence over automatic routing. `ARL_GATE=single` is an explicit
all-one-model fallback, not the routine review. Every lens must approve;
missing or malformed verdicts fail, and build/test checks remain independent.

## Gemini sidecar

Gemini is off the default panel because agy's quota is small. The sidecar adds one
Gemini reviewer back beside the normal panel, built to use as little of that quota as it
can. The panel itself does not change.

When it runs (`arl_gemini_sidecar_decision` in `lenses.sh`):

- `ARL_GEMINI_SIDECAR=1` runs it and `ARL_GEMINI_SIDECAR=0` does not, whatever the repo.
- Otherwise the owner decides: on for an owner listed in `ARL_GEMINI_SIDECAR_OWNERS`,
  `curran-gehring` by default (set it empty to turn the sidecar off everywhere on a
  machine). `tuckermilling` stays off. The owner is `ARL_REPO_OWNER` when the caller
  names it, else the owner in `repo_dir`'s `origin` URL.
- An owner that cannot be read is off, and its log says why: `repo_dir` is not a git
  checkout (a `git archive` extract: name the owner with `ARL_REPO_OWNER`), is a folder
  inside another checkout, has no `origin`, or an `origin` with no owner in it.

```sh
~/fanout-review.sh change.diff out/fan "context" /c/Dev/FirstWord     # personal: on
ARL_REPO_OWNER=curran-gehring ~/fanout-review.sh change.diff out/fan "context" /tmp/base
ARL_GEMINI_SIDECAR=0 ~/fanout-review.sh change.diff out/fan "context" /c/Dev/FirstWord
```

What it does differently from a Gemini lens:

- **One call for the data and ui briefs**, so each file is sent once. It splits by file
  only when the request passes `ARL_GEMINI_SIDECAR_MAX_BYTES` (default 300000), and
  then only the instructions repeat, never the diff or a file.
- **Trimmed context.** Each changed hunk goes with its whole enclosing function or class
  (Python by `ast`; JS, TS, Vue and other brace languages by brace matching that skips
  strings and comments), otherwise 80 lines either side, with ranges merged and real
  line numbers. A file under 300 lines goes whole; an added file is not repeated, since
  the diff holds it. `gemini_sidecar.py` decides this by rule. No model picks what
  Gemini sees, so its view stays independent.
- **Read and search, nothing else.** Gemini gets the same kind of access as the other
  reviewers: it may read and search the repository, at most 15 lookups, starting from
  the trimmed context so most reviews need few. It works in a **curated copy** of
  `repo_dir` at the change's current version: a checkout's tracked files (else all
  files), leaving out `.agents/`, `.gemini/`, `GEMINI.md`, `AGENTS.md`, `.mcp.json` and
  `mcp_config.json` (so agy never loads the repo's hooks, MCP servers, plugins or
  rules), `.env` files, `.git` and files over 1 MB. The log's `workspace:` line says
  what was left out, and `GEMINI_LOOKUPS` how many lookups each call used.
- **Path gating.** It runs only when the diff touches a data-risk path: migrations, SQL,
  schema and models, parsing and serialization, sync
  (`ARL_GEMINI_SIDECAR_PATHS_DEFAULT` in `lenses.sh`; `ARL_GEMINI_SIDECAR_PATHS`
  replaces it). Otherwise it writes one SKIPPED line.
- **Nothing kept between runs.** Every review is a full review of the exact diff it is
  given. It saves no state and reuses no earlier verdict.

`repo_dir` may be checked out at the base of the change or at its head; the sidecar
detects which by applying the diff forward or in reverse.

### How agy is held, and what is left

`agy_run.py` starts every Gemini reviewer (the sidecar and any `ARL_PANEL` Gemini lens)
with `--sandbox --disable-slash-commands` and per-call `--settings`: `toolPermission`
`request-review`, `allowNonWorkspaceAccess` false, the terminal sandbox on, no trusted
workspaces, and deny rules for `write_file(*)`, `command(*)`, `unsandboxed(*)`,
`read_url(*)`, `execute_url(*)` and `mcp(*)`, plus `read_file` denies for `~/.claude`,
`~/.claude-tuckermilling`, `~/.codex`, `~/.gemini`, `~/.ssh`, `~/.aws`, `~/.config`,
`~/.docker`, `~/.kube`, `~/.azure`, `~/.gnupg`, `~/codesign`, `~/.zshenv`, `~/.netrc`,
`~/.npmrc`, `~/.pypirc`, `~/.git-credentials`, `~/OneDrive*/Backups`, gh's
`AppData/Roaming/GitHub CLI`, and the Chrome, Edge, Brave, Firefox, Opera and Safari
profiles and the macOS keychains. agy compares paths without a drive letter and with
forward slashes, so the rules are written that way, in their own case and in lower
case. Curran's own agy settings are not touched. On agy 1.6.6 this was proven with
throwaway files: writes, commands (also when used to search or list), URL fetches (no
request reached a local server), a workspace hook, and reads of a dummy file in a
denied folder (by its path and in another case) were all refused, while reads in the
workspace worked.

The watcher reads agy's event stream as it arrives. A read or search that resolves
outside the workspace, any tool other than reading and searching that ran, a subagent,
settings that did not take (an init event without `permission_mode` request-review, or
none), or more than 15 lookups: it kills agy, discards the review, logs
`GEMINI_SIDECAR_ALERT` (`GEMINI_ALERT` for a lens), and reports "Gemini reviewer did not
run: <reason>". A refused attempt is only counted. In a review split into parts, each
part is its own agy session: a REJECT from a part that finished cleanly still counts
when another part was stopped.

What is still open, plainly:

- **A read outside the copy is detected, not prevented.** agy's settings do not refuse
  it (proven twice). The watcher kills agy as soon as the read is reported and keeps no
  reply, but by then the model has read the file, so its content has reached Google.
  The secret folders above are refused outright; anything else on the machine is not.
- **Web search is not blocked.** No permission action covers `search_web`. The watcher
  stops a run that uses it, after the query was sent.
- **`.env` files outside the copy** cannot be named in a rule (rules take folders and
  files, not name patterns). The copy leaves them out; one read elsewhere is caught as
  an outside read.
- agy still starts with its full tool list and the plugins Curran installed for himself;
  the deny rules and the watcher are what hold it. A separate OS account for reviews
  would make reads a real boundary; that comes later.

Its log is `<out_prefix>.gemini-sidecar.log`, ending in one `GEMINI_SIDECAR:` line:
`APPROVE`, `REJECT -- <reason>`, `SKIPPED -- ...`, `OFF -- <why>` or
`DID-NOT-RUN -- Gemini reviewer did not run: <reason>`. A REJECT is appended as the last
`VERDICT:` line of the data and ui logs, so it counts toward the aggregate. agy failing
(quota, outage, no result event, a non-SUCCESS status, no verdict) adds nothing: the
panel's verdict stands, and there is no OpenRouter fallback, since that is metered. Each
call's usage event is logged as `GEMINI_USAGE` (input, output, thinking, cache-read and
total tokens), with a total. `ARL_GEMINI_MODEL` (default `gemini-4-neon-high`) and
`ARL_GEMINI_TIMEOUT` (default `15m` a call) apply.

Measured on 2026-12-30 by replaying tucker_bi #1134 (a 52 KB backend diff, 8 files) on
`gemini-4-neon-high`, both runs with the same diff, context and repository rules, and
both approving: 4 calls before (the data and ui lenses, each split in two) used 350,636
tokens (263,433 input, 81,879 thinking); one sidecar call used 100,421 (67,620 input,
30,825 thinking), 71% less, in 3 m 38 s.

It runs with the panel runner (the default gate, and `ARL_GATE=nocodex`), not with
`ARL_GATE=single`. `review-gate.sh` with `ARL_REVIEW_HOST` does not forward
`ARL_GEMINI_SIDECAR` or `ARL_REPO_OWNER`, and the remote `repo_dir` is not a checkout,
so a remote review runs without it.

## Claude reviewer limits

A Claude reviewer (`claude-fanout-review.sh`) may read and search the repo copy it runs
in, and nothing else (Curran, 2026-12-30). Before, plain `claude -p` ran with the user's
own settings: `bypassPermissions`, allow rules for Read, Glob, Grep and Bash anywhere,
hooks, plugins and MCP servers. Now every lens runs with:

```
--tools "Read,Grep,Glob" --strict-mcp-config --permission-mode dontAsk
--setting-sources "" --settings '{"disableAllHooks": true}' --disable-slash-commands
```

`--setting-sources ""` loads neither the user's settings nor the reviewed repo's, so
their allow rules, hooks, plugins and `CLAUDE.md` do not apply; the subscription login
still works. Proven on Claude Code 2.1.358 with throwaway files, and once through this
script: the session had only Glob, Grep and Read and no MCP server; reads, searches
and listings outside the folder were refused ("running in don't ask mode"); Bash and
Write did not exist; and a hostile repo's `.claude/settings.json` (allow everything,
`bypassPermissions`, a SessionStart hook), `.mcp.json` and `CLAUDE.md` were all
ignored. Unlike agy, Claude's CLI enforces the boundary itself, before the read.

What a Claude reviewer no longer has:

- **Bash:** no running tests or builds, no `git log`, `blame` or `show` for history, no
  shell searches or scripts. Lenses that ran the tests now judge from the code.
- **Anything outside the repo copy:** no knowledge base, memory or sibling repos, and
  the user's `CLAUDE.md` is not loaded. The repo's `REVIEW-RULES.md` still reaches every
  lens in the prompt.
- **The web:** no WebFetch or WebSearch for documentation.
- **Everything else:** no subagents, skills, slash commands, hooks, plugins or MCP
  servers, and no Write or Edit.

## Codex reviewer limits

A Codex reviewer (`fanout-review.sh`) runs `codex exec -s read-only` without the user's
own Codex setup (Curran, 2026-12-30). Before, it loaded `~/.codex/config.toml` whole:
18 MCP servers, about 40 plugins (Gmail, SharePoint, Chrome, computer use and more), and
hooks that ran on every review, plus web search and image generation. Now every lens
adds:

```
--ignore-user-config --ignore-rules -c project_doc_max_bytes=0 -c web_search=disabled
--disable hooks plugins apps browser_use browser_use_external computer_use in_app_browser
          memories multi_agent skill_search skill_mcp_dependency_install image_generation goals
```

From the config it skips it keeps only what a review needs: `windows.sandbox` (the
Windows review relay depends on it), `forced_login_method`, `model_reasoning_effort` and
`service_tier`. Login still comes from `CODEX_HOME`. Proven on codex-cli 0.167.1 with
throwaway files: no hook ran, a repo `.codex/config.toml` MCP server did not start, the
repo's `AGENTS.md` was not loaded, and the web, image and goal tools were gone.

Still open:

- **Reads are not confined.** The read-only sandbox blocks writes, not reads: a lens
  read a dummy file outside its folder. Codex reviewers read the repo through the shell,
  so taking reads away would blind them.
- **The global `AGENTS.md` in `CODEX_HOME` still loads,** and it tells the agent to read
  the knowledge base; a separate `CODEX_HOME` would need its own login. The skills
  catalog in `~/.agents/skills` loads too.
- Subagent tools (`spawn_agent` and friends) are still offered; they run under the same
  sandbox. `apply_patch` is offered and refused by the read-only sandbox.

## Delta re-reviews

Off unless `ARL_DELTA=1`, and **off by default because replays showed it misses real
catches** (measured 2026-12-30, below). When a change has been reviewed before under the same key, each
lens of `panel-review.sh` (Codex, Claude or Gemini lenses, and the Gemini sidecar) can
review only what changed since its own last review. `review_delta.py` does the planning
and the bookkeeping; the backends only read their diff through `arl_review_input`.

**The key** is `ARL_REVIEW_KEY` (for example `owner/repo#123`). Without it, the caller's git
branch names the review (`<origin URL>#<branch>`), so running the gate from the change's
worktree is enough. With neither, every review is full and the log says
`no review key`. State is kept per key under `ARL_DELTA_STATE` (default
`~/.arl-review-state`), in one `state.json` that holds the chains and the last reviewed
diff together. It is replaced whole and read and written under a per-key lock. On the next
round the planner rebuilds the previous head from that diff and checks it against the
saved head fingerprint.

**What a delta lens gets:**

- On stdin: its review chain so far, every file the pull request changes against its
  base, its open findings from earlier rounds, then a diff of only what changed since its
  last review.
- A brief saying the verdict covers the whole pull request, not only the new changes.
- A run inside a copy of repo_dir at the previous head, so the delta applies to it the
  way a full review's diff applies to the base. It can open any file, and the whole
  pull-request diff is in `.arl-review/pr.diff`.
- The repository rules matched against the whole pull request's paths.

Lenses that approved last round still re-run as deltas, so the final 3/3 is always on the
exact head.

**Findings are cleared only when confirmed, one by one.** With `ARL_DELTA=1` every review
puts each blocking finding on its own line, `FINDING n:` (`ARL_DELTA_FINDING_RULE` in
`lenses.sh`). Finding n of round k gets the id `R<k>.<n>`; a REJECT that numbered nothing
counts as one finding. A delta lens is shown the ids that are still open and must answer
each one on its own line, `PRIOR R<k>.<n>: FIXED` or `PRIOR R<k>.<n>: NOT FIXED -- <why>`.
Only a finding's own FIXED line closes it. The rest stay open into the next round, and an
APPROVE that leaves any open is turned into
`VERDICT: REJECT -- delta re-review: earlier findings not confirmed fixed: R1.2, ...`.

**Every lens log states its chain**, for example
`REVIEW CHAIN (correctness, codex:gpt-6.1-sol): full@1a2b3c4d5e6f REJECT -> delta@7a8b9c0d1e2f APPROVE; base 3c4d5e6f7a8b`.
A delta is planned only when the lens's chain reaches the last reviewed head. Any lens
whose chain cannot be continued reviews in full. The heads are fingerprints of file
content on top of the base.

**A full review instead, with the reason logged (`delta review: <lens>: FULL -- ...`),
whenever:**

- it is the first review of the change, or there is no key;
- `ARL_REVIEW_FULL=1` is set: this run is full and starts a new chain;
- the base changed: repo_dir's files (path, size, mtime, exec bit) differ, which is what
  a moved merge base or a rebase does to a `git archive` copy;
- the repository review rules or the review briefs changed;
- the lens's reviewer changed (family or model), or the lens's reviewer cannot open files
  (OpenRouter, and Gemini panel lenses, which see only their prompt; the Gemini sidecar
  reads a curated copy and does get deltas);
- the lens's last round gave no verdict: it crashed, its verdict was neither APPROVE nor
  REJECT, a fallback reviewer answered, or the sidecar was stopped, skipped or did not run;
- the saved state does not match its own diff;
- the diff does not apply to repo_dir as its base, or the last reviewed diff no longer
  rebuilds;
- nothing changed since the last review;
- the change since then is more than `ARL_DELTA_MAX_SHARE` of the full diff (default
  0.5);
- the lens has more than 16 KB of open findings.

The sidecar's delta must also fit one agy request. When it needs more, the panel reruns
the sidecar as a full review and records it as one, so an open sidecar finding is never
dropped without a review. A sidecar review split into several requests numbers its
findings separately in each one, so it does not continue its chain: the next sidecar
review is full. A force-push on the same base needs no
special case, because the heads are compared by content.

**Limits:**

- `ARL_GATE=single` (`fanout-review.sh` alone) always reviews in full.
- OpenRouter lenses and OpenRouter fallbacks always review in full, and a fallback breaks
  that lens's chain.
- A long REJECT is kept for later rounds as every `FINDING` line plus its last 6 KB, so no
  finding loses its id or its line.
- The copy at the previous head is hard-linked to repo_dir, with the changed files
  replaced. That is safe because every reviewer runs read-only.
- The caller's free-text context is not part of the fingerprint, so describing each
  round differently does not force a full review.

**Measured (2026-12-30, real Codex `gpt-6.1-sol`, one panel at a time).** Two recorded
multi-round reviews were replayed: round 1 was seeded from the recorded full review, and
every later round ran as a delta on the real historical heads.

| Replay | Delta tokens | Full tokens | Delta panel time | Full panel time | Full-review catches the delta also made at that head |
|---|---|---|---|---|---|
| adversarial-review-loop #14, rounds 2-5 | 392,793 | 467,823 (re-run, same config) | 220 s | 276 s | 0 of 4 |
| Tucker BI drug fresh start, rounds 2-8 | 1,152,368 | 1,757,243 (recorded, older heavier config) | 740 s | 1,583 s | about 3 of 13 |

A delta costs about 16% fewer tokens than a full review under the same config, and takes
about 20% less time. Codex still reads the files it needs. But a delta misses most
defects that sit in code the pull request changed in an earlier round, which is where full
re-reviews keep finding them. In return it found a few things the full reviews did not:
a Windows startup race in #14, and a stale signing permission that the full reviews
reached only at round 7.
