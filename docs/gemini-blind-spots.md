# What Gemini caught that Codex approved

Gemini left the default panel on 2026-12-23 because its agy quota kept running out
(12-11, 12-16 to 12-18 and 12-23, and Carbon shares the same quota). This is the study
behind the numbered checks in `ARL_LENS_DATA` and `ARL_LENS_UI` (`lenses.sh`), which ask
the remaining reviewers to look for what Gemini was best at.

## The evidence

- The hosted Tucker gate's logs from 2026-10-02 to 2026-12-23: about 1,835 reviews, each
  with Codex and Claude on correctness and Gemini on data and ui, all reading the same
  prompt material. 2026-11-08 to 11-11 is left out, when no lens ran on Gemini.
- The Dev PC's fan-out logs for December, mostly personal repos.

Gemini wrote 121 rejections. On 39 of them Codex's correctness lens approved the same
diff (33 hosted, 6 local). Of the 33, Claude's correctness lens approved 29 too. Where the
follow-up commits could be matched (December, hosted), nearly every one was fixed in the
next commit or two, so these were real defects and not noise.

Part of the gap is scope, not skill: Codex was told to review only correctness. The replay
below separates the two by giving Codex the data and ui lenses.

## The 39, by kind

| Kind | Count | Example |
| --- | --- | --- |
| A view stuck after an interrupted request, or its way out hidden | 12 | A route change during a print left Print disabled on the next report |
| Framework contract | 5 | A scoped style that never matches slotted children; a call whose returned object was ignored |
| Event order | 4 | Unticking a box removed the clicked icon, so the outside-click listener closed the menu |
| Values crossing a boundary | 4 | .NET's 7-digit timestamps against a 6-digit check; a cleared number input sent as "" |
| Freshness | 4 | A cache key missing the new limit; a sibling panel not refreshed after a save |
| Layout, resize and hit targets | 3 | A drag handle measured from its drawn edge, not the text edge |
| Reused or remounted views | 2 | `?code=` applied again after the form was submitted |
| Edges and leftovers | 2 | Stale high bits in a ticket number |
| Other | 3 | A migration test that seeded its rows after the migration; parser and display disagreeing |

Gemini found these by following one piece of state or one value through every way out,
instead of reading the diff top to bottom. The checks ask for that directly.

Known Gemini false alarm: it twice called a same-day timestamp "in the future". Nothing in
the briefs copies that.

## The replay

21 past reviews, Codex `gpt-6.1-sol` with no tools, the diff and changed files inlined,
two runs each with the old briefs and the new ones:

| | Old briefs | New briefs |
| --- | --- | --- |
| Rejected for the same bug Gemini found (15 reviews, 30 runs) | 6 | 12 |
| Rejected a head every reviewer had approved (6 heads, 12 runs) | 4 | 2 |

- Giving Codex the data and ui lenses recovered some of the gap on its own; the checks
  doubled it. In at least two more reviews (the migration test, a hidden error message)
  the new briefs found the bug but listed it as a note.
- Both new-brief rejections of an approved head are the same head, where Print had been
  removed for checked-out baskets. That may be a real regression.
- Codex still missed the hardest stuck-state bugs (the two voice-conversation ones) with
  either brief. Expect to lose some of what Gemini caught.
- An earlier wording without a bar for ordinary use caught more, but rejected 4 of the 6
  approved heads, mostly over input nothing sends.

Read these as a direction, not a rate: the checks were written from the same reviews they
were tested on, the sample is small, and "same bug" was judged by reading.

A replay must run with no tools and no memory. With a shell, the lens read the knowledge
base and its own memories, which can hold the past review.

## Getting Gemini back cheaply

The Gemini sidecar (on by default for personal repos, see the README) puts Gemini back on
the diffs where it caught the most, the ones touching migrations, SQL, schema, parsing
and sync, in one call for the data and ui briefs with trimmed context. On a replay of
tucker_bi #1134 it used 100,421 tokens where the two Gemini lenses had used 350,636.

## Keeping it useful

When a defect ships that a lens could have seen, add it to the repo's `REVIEW-RULES.md`
first. Change the shared checks only for a kind of defect that repeats across repos, and
replay past diffs before and after: the wording of the rejection bar moved the results as
much as the checks did.
