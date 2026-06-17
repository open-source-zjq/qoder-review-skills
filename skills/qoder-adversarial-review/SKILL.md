---
name: qoder-adversarial-review
description: Run a steerable adversarial Qoder (qodercli) review that challenges the implementation approach, design choices, tradeoffs, and assumptions of the local git changes — not just a stricter defect pass. Accepts optional focus text. Use when the user wants their changes pressure-tested before shipping, asks to challenge a design decision or risk area (auth, data loss, races, rollback), or runs /qoder-adversarial-review. Review-only: it never edits code.
argument-hint: '[--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [focus ...]'
---

# Qoder Adversarial Review

Run a **steerable, adversarial** code review through `qodercli`, driven read-only
against the local git state. Position it as a challenge review that questions the
chosen implementation, design choices, tradeoffs, and assumptions — and where the
design could fail under real-world conditions. It is not just a stricter pass over
implementation defects.

It uses the same review target selection as `qoder-review` (working-tree, branch, or
`--base <ref>`). Unlike `qoder-review`, it can take extra **focus text** after the
flags.

## Core constraint

- This skill is **review-only**.
- Do NOT fix issues, apply patches, or suggest that you are about to make changes.
- Your only job is to run the review and present qoder's findings to the user.
- Keep the framing on whether the current approach is the right one, what assumptions
  it depends on, and where the design could fail under stress.
- After presenting findings, STOP. Ask the user which issues, if any, they want fixed
  before touching a single file. Auto-applying fixes from a review is forbidden, even
  when a fix looks obvious.

## The runner

The runner script that ships with this skill does all the heavy lifting (target
resolution, diff collection, qoder invocation with retries, JSON parsing, rendering):

```
scripts/qoder-review-run.sh
```

Run the runner from this skill's own directory (`$SKILL_DIR`, the folder containing
this SKILL.md):

```bash
bash "$SKILL_DIR/scripts/qoder-review-run.sh" \
  --kind adversarial --cwd "$(pwd)" \
  [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [--focus "<focus text>"]
```

The runner prints `OUTPUT_DIR: <dir>` followed by the rendered Markdown report, and
also writes `report.md`, `findings.json`, and `meta.json` into that output dir.

## Argument handling

- Pass the user's `--base <ref>` and `--scope` through unchanged.
- If the user asks for a stronger model or more reasoning, forward `--model <model>`
  (qodercli tiers: `Ultimate` is the highest, then `Performance`, `Efficient`, `Lite`;
  `Auto` is the default) and `--effort <level>` (e.g. `low`/`medium`/`high`). Omit both
  to keep the defaults (model `Auto`, qodercli's default effort). The user can also set
  these persistently via the `QODER_REVIEW_MODEL` / `QODER_REVIEW_EFFORT` env vars.
- Any remaining free text the user provides after the flags is the **focus**. Pass it
  verbatim via `--focus "<text>"`. Do not weaken the adversarial framing or rewrite
  the user's intent.
- `--wait` / `--background` only control execution mode (see below); they are not
  passed to the runner.

## Execution mode

- If the user passed `--wait`, run in the foreground. Do not ask.
- If the user passed `--background`, run as a background task. Do not ask.
- Otherwise, estimate the review size before asking:
  - For working-tree review: `git status --short --untracked-files=all`, plus
    `git diff --shortstat --cached` and `git diff --shortstat`.
  - For base-branch review: `git diff --shortstat <base>...HEAD`.
  - Treat untracked files or directories as reviewable work even when the diff stat
    is empty.
  - Only conclude there is nothing to review when the relevant scope is truly empty.
  - Recommend **waiting** only when the review is clearly tiny (roughly 1–2 files and
    no sign of a larger directory-sized change). In every other case, including
    unclear size, recommend **background**.
  - When in doubt, run the review rather than declaring there is nothing to review.
- Then call `AskUserQuestion` exactly once with two options, the recommended one
  first and suffixed with `(Recommended)`:
  - `Wait for results`
  - `Run in background`

## Foreground flow

Run the runner with `Bash` and wait for it:

```bash
bash "$SKILL_DIR/scripts/qoder-review-run.sh" --kind adversarial --cwd "$(pwd)" [flags] [--focus "<text>"]
```

Reviews can take a minute or more; allow a generous timeout. Then present the report
(see Presenting results).

## Background flow

Launch the runner as a background task so it detaches:

```
Bash({
  command: `bash "$SKILL_DIR/scripts/qoder-review-run.sh" --kind adversarial --cwd "$(pwd)" [flags] [--focus "..."]`,
  description: "Qoder adversarial review",
  run_in_background: true,
})
```

Tell the user the review is running in the background and that you will report the
findings when it finishes. Do not block this turn waiting for it. When the background
task completes, read its output (the rendered report) and present it.

## Presenting results

- Preserve the runner's structure: verdict, summary, findings (kept ordered by
  severity, critical first), and next steps.
- Preserve evidence boundaries: if qoder marked something as an inference or an
  assumption, keep that distinction rather than presenting it as established fact.
- Use the file paths and line numbers exactly as reported.
- If there are no findings, say so explicitly and keep any residual-risk note brief.
- If the runner reports a parse error or a failed qoder run, surface the most
  actionable stderr lines (from `qoder.stderr` in the output dir) and stop there
  instead of guessing or substituting your own review.
- If the runner reports there is nothing to review, relay that and stop.
- CRITICAL: after presenting findings, STOP. Do not change code. Ask the user which
  findings (if any) they want addressed before editing anything.
