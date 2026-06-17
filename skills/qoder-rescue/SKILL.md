---
name: qoder-rescue
description: Delegate a substantial coding task — an investigation, an explicit fix, or a continuation of earlier rescue work — to Qoder (qodercli) running as a full autonomous agent in the current repo. Write-capable by default (it edits code and runs commands); pass --read-only for a diagnosis-only pass. Use when Claude is stuck, wants a second implementation pass, needs a deeper root-cause investigation, or should hand off a long/open-ended task, or when the user runs /qoder-rescue. Returns Qoder's output verbatim.
argument-hint: '[--background|--wait] [--resume|--fresh] [--read-only] [--model <model>] [--effort <level>] [what Qoder should investigate, solve, or continue]'
---

# Qoder Rescue

Delegate a substantial engineering task to `qodercli`, running it as a full,
autonomous agent **inside the current repository**. This is the qoder-powered
counterpart of the codex plugin's `/codex:rescue`: hand Qoder an investigation, an
explicit fix request, or a follow-up on earlier rescue work, let it drive the task
to completion on its own, and return its final report **verbatim**.

Unlike `qoder-review` / `qoder-adversarial-review` (which are read-only and never
touch code), rescue is **write-capable by default**: Qoder will read, edit, and run
commands (builds, tests) to investigate and validate a fix. Use `--read-only` when
you only want a diagnosis or plan without any edits.

> **Safety.** In write mode the runner launches qodercli with
> `--permission-mode bypass_permissions` — a fully autonomous agent that edits files
> and runs shell commands with your user's privileges and **no sandbox** (qodercli
> has no write-confined mode). The charter tells it to avoid destructive/irreversible
> commands, but that is guidance, not enforcement, and can be overridden by the task
> text or by untrusted content the agent reads. Don't point write-mode rescue at a
> repo containing untrusted code/instructions; prefer `--read-only` there. The runner
> records the pre-run commit in `meta.json` so you can review (`git diff`) or undo.

## What this skill is

- A **thin forwarder** to the rescue runner. Your job is to route the request,
  handle the resume question, pick the execution mode, and relay Qoder's output.
- The final user-visible response must be **Qoder's output verbatim** — do not
  paraphrase, summarize, re-review, or add commentary before or after it.
- Do **not** do the task yourself, inspect the repo, or "verify" Qoder's work. Qoder
  is the agent here; you are only the conductor. (If a request is genuinely vague you
  may make it concrete, but forward the user's intent unchanged — do not paraphrase,
  expand scope, or inject assumptions. When in doubt, pass the text through verbatim.)

## The runner

All of the heavy lifting (state resolution, prompt building, qodercli invocation
with write-safe retries, session capture, rendering) is done by the runner script
that ships with this skill:

```
scripts/qoder-rescue-run.sh
```

Run it from this skill's own directory (`$SKILL_DIR`, the folder containing this
SKILL.md):

```bash
bash "$SKILL_DIR/scripts/qoder-rescue-run.sh" task --cwd "$(pwd)" \
  --task "<the user's request, verbatim>" \
  [--resume|--fresh] [--read-only] [--model <model>] [--effort <level>]
```

The runner prints `OUTPUT_DIR: <dir>` followed by Qoder's verbatim final message,
and also writes `result.md`, `meta.json`, `prompt.txt`, and `raw.json` into that
output dir.

## Argument handling

Parse the user's input into routing flags and task text:

- `--background` / `--wait` are **execution-mode** flags for you (see below). Do
  **not** forward them to the runner, and do not treat them as part of the task text.
- `--resume` / `--fresh` are **thread-routing** flags (see below). Forward the chosen
  one to the runner; do not treat them as part of the task text.
- `--read-only` (also `--readonly`) forces a diagnosis-only pass. Forward it.
  **Default to write-capable** (omit `--read-only`) unless the user explicitly asks
  for read-only behavior, or only wants a review, diagnosis, plan, or research with
  no edits.
- `--model <model>` and `--effort <level>` are runtime controls. Forward them.
  qodercli model tiers: `Ultimate` (highest) › `Performance` › `Efficient` › `Lite`;
  `Auto` is the default. Effort maps to `--reasoning-effort` (e.g.
  `low`/`medium`/`high`). Leave both unset unless the user asks. The user can also set
  `QODER_RESCUE_MODEL` / `QODER_RESCUE_EFFORT` persistently.
- Everything else is the **task text**. Pass it through **verbatim** via `--task`. Do
  not rewrite the user's intent.
- If the user supplied no task text and is not resuming, ask what Qoder should
  investigate or fix, and stop.

## Thread resume (continue vs new)

Qoder persists each rescue as a session; rescue can continue the last one.

- If the user passed `--resume`, do not ask — forward `--resume`.
- If the user passed `--fresh`, do not ask — forward `--fresh`.
- Otherwise, before starting, check for a resumable thread:

```bash
bash "$SKILL_DIR/scripts/qoder-rescue-run.sh" resume-candidate --cwd "$(pwd)"
```

  This prints JSON like `{"available": true, "candidate": {...}}`.

  - If `available` is `true`, call `AskUserQuestion` **exactly once** with two options:
    - `Continue current Qoder thread`
    - `Start a new Qoder thread`

    If the user is clearly giving a follow-up instruction such as "continue", "keep
    going", "resume", "apply the top fix", or "dig deeper", put
    `Continue current Qoder thread (Recommended)` first. Otherwise put
    `Start a new Qoder thread (Recommended)` first.

    On "continue", forward `--resume`. On "new", forward `--fresh`.
  - If `available` is `false` (or it reports a run already in progress), do not ask.
    Route normally (a fresh run).

When resuming, the task text may be empty — Qoder will pick up where it left off.

## Execution mode

Rescue does **not** ask about wait-vs-background (that distinguishes it from the
review skills). Decide as follows:

- If the user passed `--wait`, run in the **foreground**.
- If the user passed `--background`, run in the **background**.
- If neither, choose by the shape of the task: a small, clearly bounded request runs
  in the **foreground**; a complicated, open-ended, multi-step, or likely-long-running
  task runs in the **background**.

## Foreground flow

Run the runner with `Bash` and wait for it. Rescue tasks can take several minutes
(Qoder is doing real work), so allow a generous timeout.

```bash
bash "$SKILL_DIR/scripts/qoder-rescue-run.sh" task --cwd "$(pwd)" --task "<text>" [flags]
```

Then present Qoder's output (see Presenting results).

## Background flow

Launch the runner as a background task so it detaches:

```
Bash({
  command: `bash "$SKILL_DIR/scripts/qoder-rescue-run.sh" task --cwd "$(pwd)" --task "<text>" [flags]`,
  description: "Qoder rescue",
  run_in_background: true,
})
```

Tell the user the rescue is running in the background and that you will report its
result when it finishes. Do not block this turn waiting for it. When the background
task completes, read its output and present Qoder's result following **Presenting
results** below (verbatim, stripping only the leading `OUTPUT_DIR:` line).

## Presenting results

- Return Qoder's final message **verbatim** — it is the deliverable. Strip only the
  leading `OUTPUT_DIR: <dir>` line.
- Because rescue is write-capable, Qoder may have **already edited files and run
  commands**. Do not re-apply or "finish" its work, and do not start your own review;
  just relay what it reported. If the user wants the changes reviewed, point them to
  `/qoder-review`.
- If the runner exits non-zero, relay the situation honestly:
  - exit `5` (fatal): surface the actionable error; if it looks like auth, tell the
    user to run `qodercli login`.
  - exit `6` (interrupted): a transient failure or signal hit a write run that may
    have already edited the tree, so the runner stopped rather than risk
    double-applying. Relay the runner's stderr hint: if a session was saved, the user
    can continue with `/qoder-rescue --resume`; if not, they should review the partial
    edits (`git status` / `git diff`) and re-run with `--fresh`.
  - exit `7` (already running): another rescue is in progress for this repo. Tell the
    user to wait for it (or run in a separate git worktree); do not force a second run.
  - other non-zero: surface the most actionable lines from the output / `qoder.stderr`
    in the output dir, and stop rather than guessing.
- Do not invent a result. If Qoder returned nothing usable, say so and point at the
  output dir.

## Scope note

This skill replicates `/codex:rescue`. The codex plugin's separate job-control
commands (`/codex:status`, `/codex:result`, `/codex:cancel`) are out of scope here:
background results surface automatically when the task finishes, the latest session
is always resumable via `--resume`, and a background run can be stopped with Claude
Code's own background-task controls.
