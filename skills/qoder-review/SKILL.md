---
name: qoder-review
description: Run a normal read-only Qoder (qodercli) code review of the local git state — uncommitted working-tree changes or a branch diff against a base ref. Use when the user asks for a Qoder review, a code review of their current changes, or runs /qoder-review. Review-only: it reports findings and never edits code.
argument-hint: '[--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]'
---

# Qoder Review

Run a normal code review through `qodercli`, driven read-only against the local git
state. This is the qoder-powered counterpart of a standard code review: it surfaces
real, material implementation defects (bugs, correctness, security, data handling,
error paths) and returns a structured, severity-ordered report.

For a review that challenges the *approach* and design choices (and that accepts a
focus area), use the `qoder-adversarial-review` skill instead.

## Core constraint

- This skill is **review-only**.
- Do NOT fix issues, apply patches, or suggest that you are about to make changes.
- Your only job is to run the review and present qoder's findings to the user.
- After presenting findings, STOP. Ask the user which issues, if any, they want
  fixed before touching a single file. Auto-applying fixes from a review is
  forbidden, even when a fix looks obvious.

## The runner

All of the heavy lifting (target resolution, diff collection, qoder invocation with
retries, JSON parsing, rendering) is done by the runner script that ships with this
skill:

```
scripts/qoder-review-run.sh
```

Run the runner from this skill's own directory (`$SKILL_DIR`, the folder containing
this SKILL.md):

```bash
bash "$SKILL_DIR/scripts/qoder-review-run.sh" \
  --kind review --cwd "$(pwd)" \
  [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]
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
- `/qoder-review` is a normal review. It does **not** take custom focus text. If the
  user supplied focus text or wants to challenge a design decision, tell them to use
  `qoder-adversarial-review` instead, and do not invent focus text yourself.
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
bash "$SKILL_DIR/scripts/qoder-review-run.sh" --kind review --cwd "$(pwd)" [flags]
```

Reviews can take a minute or more; allow a generous timeout. Then present the report
(see Presenting results).

## Background flow

Launch the runner as a background task so it detaches:

```
Bash({
  command: `bash "$SKILL_DIR/scripts/qoder-review-run.sh" --kind review --cwd "$(pwd)" [flags]`,
  description: "Qoder review",
  run_in_background: true,
})
```

Tell the user the review is running in the background and that you will report the
findings when it finishes. Do not block this turn waiting for it. When the background
task completes, read its output (the rendered report) and present it.

## Presenting results

- Preserve the runner's structure: verdict, summary, findings (kept ordered by
  severity, critical first), and next steps.
- Use the file paths and line numbers exactly as reported.
- If there are no findings, say so explicitly and keep any residual-risk note brief.
- If the runner reports a parse error or a failed qoder run, surface the most
  actionable stderr lines (from `qoder.stderr` in the output dir) and stop there
  instead of guessing or substituting your own review.
- If the runner reports there is nothing to review, relay that and stop.
- CRITICAL: after presenting findings, STOP. Do not change code. Ask the user which
  findings (if any) they want addressed before editing anything.
