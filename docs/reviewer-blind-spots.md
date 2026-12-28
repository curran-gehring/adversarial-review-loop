# What Codex and Claude catch that the other approves

From 2026-12-28 a change is reviewed by the other family: Codex (`gpt-6.1-sol`) reviews
what Claude wrote, and Claude (`sonnet`) reviews what Codex wrote. Gemini is off the
panels. Alex's and Michael's Codex agents write most of the Tucker traffic, so Claude now
reviews most of it alone.

This study is behind the numbered checks in `ARL_LENS_CORRECTNESS` (`lenses.sh`). It
follows [gemini-blind-spots.md](gemini-blind-spots.md), which gave the `data` and `ui`
briefs their checks, and uses the same method and caveats.

## The evidence

The hosted Tucker gate ran Codex and Claude side by side on the correctness lens, with
the same prompt, from 2026-10-02. Two sources cover it:

- The gate's logs from 2026-10-02 to 2026-12-23, copied off the mac-mini for the Gemini
  study. They could not be read again for this study: the log directory belongs to the
  `reviewgate` user and `sudo -n` asks for a password.
- The gate's receipts on tuckermilling/tucker_bi and tuckermilling/plc-programs PRs from
  2026-12-23 to 12-28.

| Correctness verdicts, about 1,860 reviews | Count |
| --- | --- |
| Both approved | 1,062 |
| Both rejected | 40 |
| Codex rejected, Claude approved | 736 |
| Claude rejected, Codex approved | 10 |
| A lens gave no verdict | 14 |

Codex was `gpt-5.6-luna` until mid-November and `gpt-6.1-sol` after it. Claude was
`sonnet` throughout. The agent-channel receipts tie 467 of the disagreements to a head
and its author. Of the Codex-only rejections among them, 257 were of code written by
Alex's or Michael's Codex agents. Under the new rule, Claude alone reviews code like that.

### Were the rejections real?

Authors fix whatever the gate rejects, so a fix in the next commit shows that the author
agreed, not that the defect was real. With that caveat:

- All 14 disagreements replayed below were fixed in the next commit or two, and each
  fix's commit message names it. I read two of the fixes, a cap that let 3,001 rows
  through and a retry block that carried over to the next ticket. Both defects were real.
- Across the 467 traced reviews, authors disputed 5 findings, all from `gpt-5.6-luna` on
  diff-only prompts in October. Two were the same claim, a missing `)` that the
  generator already wrote.
- One real finding was too small to matter: a 3,000-row cap that held 3,001 rows. Under
  the new bar, both models list it as a note.

## Kinds

These are the Codex-only rejections grouped by keyword over their one-line reasons. A
reason counts toward the first kind it matches, so the counts are approximate.

| Kind | Count | Example |
| --- | --- | --- |
| Check then act | 153 | A launcher checks that no client is running, then starts one, while the desktop shortcut can start one in between |
| Late completion | 150 | A refetch started during a save lands after the save and puts back the old value |
| Release on every way out | 86 | A microphone stays on when the PIN confirmation is withdrawn mid-recording |
| Ordinary edge values | 54 | A fit with a single weekday divides by zero and draws NaN |
| Counts and limits | 35 | A 40 t minimum enforced on the run but not on its deferred remainder |
| Checks that check the change | 29 | A verification script reads `Release/Open Original Clone.js`, which this change does not ship |
| One value in two forms | 27 | Two rounding paths, so displayed lots don't sum to the displayed target |
| Switching the subject | 23 | A guidance hold on one ticket disables Retry on the next ticket |
| Kinds of failure | 20 | An ambiguous Gmail server error reported as failed when the message may have gone |
| Every way in | 10 | A camera mounted with a frame already present stays blank until the next frame |
| Other: a domain rule | 139 | A production day closed before a run that crosses 04:00 has finished |

The 10 Claude-only rejections:

| Kind | Example |
| --- | --- |
| First run and empty input | Startup raises when no tenant exists yet, so the first tenant can never be created |
| One value in two forms | Unchanged rows compared as `Decimal` against float and in a set-dependent order, so they look changed |
| Partial taken for complete | A cache that single saves can fill counts as fully loaded because it is not empty |
| Kinds of failure | A transient 403 ("duplicate source" after a network drop) treated as permanent, so the reader exits |
| Equal at the boundary | `>=` against a watermark drops the nightly full refresh when nothing changed |
| Covered by the Gemini checks | 7-digit timestamps against a 6-digit pattern; stale high bits in a ticket, twice; `?code=` applied again after a submit; a scoped print rule that no longer reaches a moved child |

### Why Claude approved them

In the replay, Claude usually saw the bug and filed it as a note. It wrote "I found no
ordinary path to this", "latent", "the lack of a shared lock is documented" or "minor,
non-blocking", and approved. With the old brief, on the 9 Codex-only cases, it blocked
for the bug in 6 of 18 runs and named it only as a note in 4 more. It did the same on the
Gemini cases: it called the stuck Print button "minor, non-blocking" and said it found
"no ordinary path" to the recovery message it saw was hidden.

Claude also reasons wrongly about some framework rules. Twice it decided that Vue's
scoped attribute would land on the parent of a slotted row, and approved the selector
that Gemini and Codex rejected.

## The change to `lenses.sh`

`ARL_LENS_CORRECTNESS` keeps its first sentence. It then gets the walk-through and bar
the `data` and `ui` briefs already use, plus one more note ("another person's edit not
yet shown by a view that does not poll"), and ten numbered checks:

> (1) Late completion (the most common miss): for every request, callback, timer, poll and
> event handler the change adds or touches, ask what happens when it finishes after
> something newer began: another request or save, a switch to another record, ticket,
> user, session or scope, a route change, unmount, or the access that allowed it ending. A
> late result must not overwrite newer state, act on the wrong record, or move the user.
> (2) Check then act: a check and the write it guards run under the same lock, transaction
> or snapshot, and a check made before waiting on a lock, a query or the network is made
> again after it. Consider two tabs, two handlers for one gesture, two workers or a second
> launch doing the same thing at once, and a reader that can open a file while it is half
> written. (3) Release on every way out: a microphone, camera, timer, subprocess, lock,
> claim, connection or object URL that the change acquires is released on success, error,
> cancel and unmount, and when the condition that allowed it ends, such as a confirmation
> withdrawn or a token expiring. (4) Switching the subject: state that belongs to one
> record, ticket, user or scope (a retry block, a draft, a pending upload, a selection, an
> open detail) is reset or keyed when the view moves to another, so the next one starts
> clean. (5) Every way in, for a live view (a feed, a status, a poll): it shows the current
> state when it mounts with data already present, becomes visible again, resumes or
> reconnects, and does not wait for the next change to catch up. (6) Counts and limits: a
> cap still holds after the item being added (at most N, not N+1); a comparison at a
> boundary or watermark takes the intended side when the values are equal; a rule added
> for one path holds on every path that needs it (each branch, a remainder, a retry, the
> other caller). (7) Ordinary edge values: empty, one item, all values equal, zero as a
> real value and not as missing, a denominator or fit that a narrow filter makes zero, and
> the first run on a fresh install. (8) One value in two forms: an unchanged or duplicate
> check compares like with like (decimal with float, text with number, ordered with
> unordered), and a cache that single writes can fill is not treated as complete because
> it is not empty. (9) Kinds of failure: a refusal given for a passing reason (a duplicate
> session still retiring, a lock still held, a server restarting) is retried, and only a
> permanent one stops the work for good. (10) Checks that check
> the change: a test, audit or verification step reads the file, fixture or build that
> this change actually ships.

`ARL_LENS_DATA` and `ARL_LENS_UI` are unchanged. The evidence did not show Claude needing
a new check there: on the Gemini cases it missed bugs that existing checks already
name, and the one fix tried, a firmer bar, made things worse (below).

## The replay

Each review ran with no tools and no memory, with the diff and the changed files inlined
the way the gate sent them (full, or the diff alone with 40 lines of context). Every
review ran twice on each brief.

- Codex: `codex exec -s read-only --ephemeral --ignore-user-config` with the shell, exec,
  browser, plugin and memory features disabled, as the gate runs it.
- Claude: `claude -p --model sonnet --tools "" --strict-mcp-config --setting-sources ""
  --no-session-persistence`, with auto-memory off and no API key in the environment.
  Without `--setting-sources ""`, `claude -p` on this PC loads the global CLAUDE.md,
  which names these projects.

The cases:

- 9 Codex-only rejections from 2026-11-13 to 12-28 on the correctness lens, plus the
  3,001-row cap, which is left out of the counts.
- 4 Claude-only rejections, on the correctness lens.
- 8 of the Gemini-only cases from the earlier study, on their `data` or `ui` lens.
- 6 heads every reviewer approved, on the correctness lens and on their own lens.

"Caught" means the review rejected and named the same bug as a blocking finding, judged
by reading the review. "Note" means the review named the bug but did not block on it.

The correctness lens, old brief against new, with 2 runs per case. The new-brief columns
combine two rounds: the final wording of check (9) was run on the approved heads and on
the two cases it touches (the 403 and the refetch), and the other cases ran on wording
that differed only in (9).

| Correctness lens | Claude, old | Claude, new | Codex, old | Codex, new |
| --- | --- | --- | --- | --- |
| Codex-only bugs caught (9 cases, 18 runs) | 6 | 4 | 12 | 15 |
| ...named only as a note | 4 | 2 | 0 | 0 |
| Claude-only bugs caught (4 cases, 8 runs) | 7 | 8 | 0 | 7 |
| Approved heads rejected (6 heads, 12 runs) | 0 | 1 | 4 | 9 |

The Gemini-only cases on their own lens, with the `data` and `ui` briefs as they are on
main. The Codex column is from the earlier study's runs on these 8 cases:

| `data` and `ui` lenses | Claude | Codex |
| --- | --- | --- |
| Gemini-only bugs caught (8 cases, 16 runs) | 6 | 10 |
| Approved heads rejected (6 heads, 12 runs) | 3 | 2 |

What this shows:

- **Codex gains the most.** With the new checks it caught 7 of the 8 Claude-only runs,
  up from none, and 15 of 18 Codex-only runs, up from 12. Check (7) found the fresh
  install, (8) found the half-filled cache and the `Decimal` comparison, and (9) found
  the 403 that should have been retried.
- **The checks barely move Claude.** It caught 4 of the 18 Codex-only runs with the new
  brief and 6 with the old one, which is within noise for a sample this small. Across
  every brief, Claude found the stuck camera frame, the missing 40 t check on the
  remainder, the launch race and the microphone left on, but called each a note,
  "latent", "documented" or something that "predates this change". It kept its own
  catches (8 of 8) and stayed quiet on approved heads.
- **Codex now rejects more approved heads.** It rejected 9 of 12 runs on them, up from 4.
  Four of the 9 are on the two heads it also rejected with the old brief. The new ones
  include a promotion that skips the expected-status check that cancellation and line
  edits send, which looks real, and a PDF that prints the date range the user clicked
  after they changed the filter, which is a judgment call. Expect Claude's code to come back from Codex with
  more findings than before.
- **On the `data` and `ui` lenses, Claude misses what the checks already name.** It
  missed the stuck Print button, the migration test that seeds after migrating, the
  hidden recovery message, the scoped style, and the stuck voice composer, while Codex
  missed 3 of those 5. No new check is indicated, so those briefs are unchanged.

Three variants were tried and dropped:

- **A firmer bar on all three lenses.** It said that timing is ordinary use (a slow or
  repeated request, a double tap, a second tab, a token expiring, a late reply) and that a
  reachable defect must block. Claude still caught 4 of 18, but approved-head rejections
  rose to 5 of 12 for Claude and 10 of 12 for Codex on correctness, and to 8 of 12 for
  each on `data` and `ui`.
- **A clause aimed at Claude's own reasons for demoting** ("does not become a note
  because it needs a particular timing, because code outside this diff might prevent it,
  or because a comment or document admits it"). Claude still caught 4 of 18, and its
  approved-head rejections rose to 4 of 12.
- **A wider check (9) and check (5) on every view.** The earlier wording asked for any
  write with an unknown outcome to be reported as unknown, and for every view to refresh
  when it is shown again. Codex then rejected approved heads for writes that might have
  committed before a timeout and for a panel that does not reload when it is reopened.
  Check (9) now covers only refusals given for a passing reason, and check (5) only
  live views.

The gap that matters most under the new rule is Claude reviewing Codex's code. The
wording of the brief does not close it. Claude sees most of these defects and decides
they are too unlikely to block on. A structural remedy is outside this study: for
example, sending Claude's notes back to the author, or keeping a Codex correctness lens
on Codex-authored diffs that touch async UI or locking code.

## Closing the Claude gap: Opus, and blocking on checked notes

Curran chose to test two fixes for Claude reviewing Codex's code before deciding. A
second replay, run on 2026-12-28 with the briefs from `c87f10f` and the same harness as
above, tried them on:

- the 9 Codex-only correctness cases,
- the 8 Gemini-only cases, each on its own `data` or `ui` lens,
- the 6 approved heads, on the correctness lens and on their own lens.

Each case ran twice per arm:

- **A.** Claude Opus (`--model opus`, which resolved to `claude-opus-5-6`), briefs
  unchanged.
- **B.** Claude Sonnet with this rule appended to the rules text, not to the briefs:
  "Any finding that matches one of your brief's numbered checks is blocking, even when
  you judge it unlikely, latent, documented elsewhere or older than this change. Only
  findings outside those checks may be notes."
- **C.** Claude Opus with the same rule.
- **D.** No new runs. Arm A's reviews are rescored so that an approval counts as a
  REJECT when its notes name a defect that matches a numbered check, judged by reading.
  A target bug counts as caught if a review names it anywhere.

The Sonnet and Codex rows repeat the results above. Their Gemini-case and own-lens rows
use the `data` and `ui` briefs, which `c87f10f` did not change.

| Arm | Codex-only caught (18) | ...note only | Gemini-only caught (16) | ...note only | Approved heads rejected, correctness (12) | ...own lens (12) |
| --- | --- | --- | --- | --- | --- | --- |
| Sonnet | 4 | 2 | 6 | 2 | 1 | 3 |
| A. Opus | 4 | 7 | 6 | 1 | 2 | 3 |
| B. Sonnet, notes block | 15 | 2 | 14 | 0 | 9 | 9 |
| C. Opus, notes block | 9 | 3 | 11 | 0 | 8 | 10 |
| D. Opus, notes counted | 11 | - | 7 | - | 8 | 10 |
| Codex | 15 | 0 | 10 | 0 | 9 | 2 |

- **Opus alone changes nothing.** It caught the same 4 of 18 as Sonnet. It also named
  7 more as notes ("documented", "no ordinary trigger", "minor gap").
- **The rule closes the gap for Sonnet.** With the rule, Sonnet caught 15 of 18
  Codex-only runs, as many as Codex. It caught 14 of 16 Gemini-only runs, more than
  Codex's 10. Twice it still listed a target as a non-blocking note despite the rule.
  It still misread the scoped style once.
- **Opus with the rule does worse than Sonnet with it.** It kept filing the launch race
  as "a small gap the README acknowledges", and it missed the expiry timer in both runs.
- **The rule costs approved heads.** On correctness, Sonnet with the rule rejects
  approved heads as often as Codex: 9 of 12 runs. On the `data` and `ui` lenses it
  rejects 9 of 12, against 2 or 3 for either model without it. Each of these rejections
  leads with code the change added, such as a scanner banner that says "ready" with no
  scan, Print removed from checked-out baskets, or a report shortcut that silently
  disappears when its load fails. About one in four also bundles an older weakness,
  such as a reload with no sequence guard. (A first reading of the Opus notes called most
  of them older weaknesses. The arm B2 check below corrected that.)
- **Counting notes mechanically (D) does less than asking for it.** It catches 11 of 18
  and 7 of 16, because Opus never mentions many of the target bugs at all. It still
  rejects 8 and 10 of 12 approved-head runs, because almost every review notes something
  that fits a check.

**Recommendation: arm B.** Keep Sonnet as the Claude reviewer and append the rule to the
rules text when Claude is the reviewer. It is the only arm that matches Codex on the
bugs Codex catches. It is also the best of all six on the Gemini cases. Accept that
Codex-authored PRs will take more review rounds, about as many as Claude-authored PRs
now take from Codex. Two things are untested:

- **Codex with the rule.** The rule is worded family-neutrally, but Codex already blocks
  on nearly every check it names. Adding it to Codex's prompt could push Codex's 2 of 12
  own-lens rejections toward Sonnet's 9. Apply it only to Claude reviewers until a Codex
  replay says otherwise.
- **Dropping "or older than this change".** That phrase drives most of the extra
  approved-head rejections. A version without it would probably keep most of the catches
  and fewer of the rejections, but it has not been run.

Wall time was 73 minutes for 174 runs, 3 at a time: 58 per arm. Median run time was
61 s for Opus, 66 s for Opus with the rule, and 82 s for Sonnet with the rule, which
wrote longer reviews. Arm D needed no runs. It took about 20 minutes of reading.

### Arm B2: block only what the change introduces

Curran then tested a narrower rule, in case "older than this change" was what drove the
approved-head rejections. Arm B2 is Sonnet on the `c87f10f` briefs with this rule
appended to the rules text instead:

> Any finding that matches one of your brief's numbered checks and that this change
> introduces or makes reachable is blocking, even when you judge it unlikely, latent or
> documented elsewhere. A weakness that was already reachable before this change is a
> note.

It used the same cases and harness, with two runs each: 58 runs in 30 minutes, 3 at a
time.

| Arm | Codex-only caught (18) | ...note only | Gemini-only caught (16) | ...note only | Approved heads rejected, correctness (12) | ...own lens (12) |
| --- | --- | --- | --- | --- | --- | --- |
| B. Sonnet, notes block | 15 | 2 | 14 | 0 | 9 | 9 |
| B2. Sonnet, change-introduced only | 10 | 4 | 12 | 2 | 8 | 10 |

- **The narrower rule gives back catches without saving rejections.** B2 lost 5
  Codex-only catches and 2 Gemini-only catches, and rejected approved heads 18 times
  against B's 18. The lost catches are the ones the clause invites Sonnet to excuse. In
  one run it called the launch race "already possible" before the change, which added a
  second launcher. Twice it said the deferred-remainder case "needs" an unusual caller.
  Once the withdrawn-confirmation microphone leak was only a question, and in both runs
  it missed the expiry timer.
- **The approved-head rejections that remain are change-introduced.** All 18 lead with
  code the change added:
  - `c141`: a session-wide popup stack and keypad token that the change adds, shared
    across tabs and reloads (3 runs).
  - `c845`: the new PDF tab that iframes a multi-page PDF, which phones show as one page
    (2 runs).
  - `c863`: a new refresh-key reload that drops an open order's edits and errors
    mid-save, and a new ETA field that saves a half-typed date as "no ETA" (3 runs).
  - `c901`: an entry mode that carries over to the next lot, a Refresh button hidden in
    the new no-sync state, and a new blank-count confirmation titled "Save 0 lb" when it
    saves more (4 runs).
  - `c902`: the new scanner banner that says "ready" with no scan, and Print removed from
    checked-out baskets (4 runs).
  - `c926`: the new report shortcuts, which vanish without a message when their load
    fails (2 runs).

  Two of the 18 also carry an older weakness alongside: a reload with no sequence guard,
  and a delete that does not recheck the basket's state. Several, the scanner banner and
  the removed Print above all, look like real defects that the original four-lens panel
  approved. These heads are approved, not clean.

**Recommendation: B, not B2.** The narrower rule does not buy fewer rejections. It only
gives Sonnet back the excuse it used before. Much of the price of B is findings that
look real.

### Appending the rule only for Claude

Curran turned arm B on for Claude reviewers on 2026-12-28. The local gate carries it
as `ARL_LENS_RULES_CLAUDE`, which `claude-fanout-review.sh` appends. The hosted gate
change is a separate tucker_bi PR.

The rule should reach Claude and nothing else. Its text should live once, in
`lenses.sh`, as the briefs do:

1. **`lenses.sh`:** add `ARL_LENS_RULES_CLAUDE` with arm B's wording. List it in the
   `Exposes:` header. Leave `ARL_LENS_RULES` unchanged, so the codex, openrouter and
   gemini backends never see the rule.
2. **`claude-fanout-review.sh`:** build its rules as
   `RULES="$ARL_LENS_RULES $ARL_LENS_RULES_CLAUDE"`. **`panel-review.sh` needs no
   change.** It already sends every `claude:` lens to that script, so `gate.sh`'s default
   panel for a Codex author picks up the rule, and so does any `ARL_PANEL` that names
   `claude:`. In `tests/panel.test.sh`, add a stubbed `claude` and `codex` that capture
   their stdin. Assert that the claude prompt carries the rule and the codex prompt does
   not.
3. **The hosted gate, `macmini-agent/review-lenses.mjs`:**
   - Add `['claudeRules', 'ARL_LENS_RULES_CLAUDE']` to `BRIEF_VARS`, and fail loudly if
     it is empty.
   - Have `loadLensBriefs` return rules per runner kind:
     `{ codex: base + RULES_SUFFIX, claude: base + ' ' + claudeRules + RULES_SUFFIX }`.
   - **Keep `RULES_SUFFIX` as it is.** It is family-neutral harness text, and putting the
     rule there would split the text between two repos.
4. **The hosted gate, `review-runner.mjs`:**
   - Build the prompts after `reviewerKind(entry.requester)`, and pass
     `lenses.rules[kind]`.
   - Relax the `lenses.rules` type check to accept that object.
   - The codex-to-OpenRouter fallback runs a GPT model, so it keeps the codex rules.
   - In tests, assert that a review requested by `alex` sends Claude the rule, and one
     requested by `curran` sends Codex none.
   - This is in tucker_bi, so it needs an issue and a PR there.

## Caveats

- The checks were written from the same reviews they were tested on, and the sample is
  small. Read the results as a direction, not a rate.
- Only 1 of the 14 rebuilt diffs matches the gate's diff hash. The others were rebuilt
  from the PR's base, which may be a later main than the gate saw, so a few diffs carry
  more or less context than the original review did. Each still contains the code
  behind its finding.
- The approved heads are not proven clean. Codex rejected two of them on the old brief
  too, for a basket screen that reports a scanner as ready without evidence and for a
  stale snapshot in a count dialog. The Gemini study already thought one of these might
  be a real regression.
- The kinds table groups one-line reasons by keyword, so it shows proportions, not exact
  counts.
- Claude's replay used `sonnet` on this PC. The hosted gate runs the same model under its
  own account, with no CLAUDE.md.

## Keeping it useful

When a defect ships that a lens could have seen, add it to the repo's `REVIEW-RULES.md`
first. Change the shared checks only for a kind of defect that repeats across repos.
Replay past diffs on both families before and after any change, and count rejections of
approved heads as well as catches. Here, the bar's wording moved both models more than
the checks did.
