# qoder-review-skills

**Qoder-powered code-review & task-delegation skills for [Claude Code](https://docs.anthropic.com/en/docs/claude-code).**

English | [简体中文](./README.zh-CN.md)

A small pack of Claude Code [skills](https://docs.anthropic.com/en/docs/claude-code/skills) that put
[**Qoder**](https://qoder.com)'s `qodercli` binary to work in your repo:

- two **read-only** code-review skills that audit your local git changes and return a structured,
  severity-ordered report — they never touch your code; and
- one **write-capable** rescue skill that hands a whole task to Qoder running as an autonomous agent.

| Skill | Mode | What it does |
|-------|------|--------------|
| `qoder-review` | read-only | Standard, defect-focused review — finds real bugs, correctness errors, security issues, data-handling and error-path problems. |
| `qoder-adversarial-review` | read-only | Steerable **challenge** review — questions the design, approach, tradeoffs, and assumptions, and where the change could fail under real-world stress. Accepts free-text focus (e.g. `auth`, `data loss`, `races`, `rollback`). |
| `qoder-rescue` | **write** by default (`--read-only` available) | Delegates a whole task — an investigation, an explicit fix, or a continuation of earlier work — to Qoder as a full autonomous agent in your repo. It reads, edits, and runs commands, then returns its report **verbatim**. |

## Inspiration

This project is inspired by — and a structural port of — OpenAI's
[**openai/codex-plugin-cc**](https://github.com/openai/codex-plugin-cc), which brings *Codex* into
Claude Code to review code and delegate tasks. `qoder-review-skills` reuses the same ideas and output
contracts, but swaps the engine: everything is driven by **Qoder (`qodercli`)** instead of OpenAI
Codex. The three skills mirror the codex plugin's `/codex:review`, `/codex:adversarial-review`, and
`/codex:rescue`; the review runner's git-target resolution, the JSON review-output schema, and the
Markdown rendering all mirror the codex plugin's behavior so the two feel familiar side by side.

> codex-plugin-cc is licensed Apache-2.0; this project is MIT. It is an independent,
> community-built project and is not affiliated with or endorsed by OpenAI or Qoder.

## Requirements

- [`qodercli`](https://qoder.com) installed and on your `PATH` (override with `QODERCLI_BIN`)
- `python3` (standard library only — no pip installs)
- `git` and `bash`
- A git repository (the skills operate on a repo, not loose files)

## Installation

These are standard Claude Code skills. Copy each skill directory into your Claude Code skills folder:

```bash
# Personal (available in every project)
mkdir -p ~/.claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review skills/qoder-rescue ~/.claude/skills/

# …or per-project (committed alongside a repo)
mkdir -p .claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review skills/qoder-rescue .claude/skills/
```

Once installed, invoke them in Claude Code as `/qoder-review`, `/qoder-adversarial-review`, and
`/qoder-rescue`.

You can also run a skill directly, without Claude Code:

```bash
# read-only review
bash skills/qoder-review/scripts/qoder-review-run.sh --kind review --cwd "$(pwd)" --scope working-tree

# delegate a task (write-capable)
bash skills/qoder-rescue/scripts/qoder-rescue-run.sh task --cwd "$(pwd)" --task "investigate the flaky auth test and fix it"
```

## Usage

```
/qoder-review             [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]
/qoder-adversarial-review [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [focus ...]
/qoder-rescue             [--background|--wait] [--resume|--fresh] [--read-only] [--model <model>] [--effort <level>] [task ...]
```

**Review skills** (`qoder-review`, `qoder-adversarial-review`):

- **`--scope`** — `auto` (default) reviews your working-tree changes if the tree is dirty, otherwise
  the branch diff; `working-tree` and `branch` force one or the other.
- **`--base <ref>`** — review the branch diff against a specific base ref (e.g. `--base origin/main`).
- **`--wait` / `--background`** — run in the foreground or as a detached background task.
- **`focus ...`** *(adversarial only)* — free text that steers the review toward a specific risk area.

After presenting findings, the review skills **stop** — they ask which issues (if any) you want fixed
before touching a single file. Auto-applying fixes from a review is intentionally forbidden.

**Rescue skill** (`qoder-rescue`):

- **`--read-only`** — diagnosis/plan only, no edits. Omit it to let Qoder edit code and run commands
  (the default).
- **`--resume` / `--fresh`** — continue the last rescue session for this repo, or start a new one.
- **`--background` / `--wait`** — detach a long task, or wait in the foreground.

Rescue returns Qoder's final report **verbatim**. Because it is write-capable, Qoder may have already
edited files and run commands; to review what it did, use `/qoder-review` afterward.

All three skills accept **`--model` / `--effort`** to pick the Qoder model tier and reasoning effort
(see [Configuration](#configuration)).

Examples:

```bash
# Review the current working tree, standard stance
/qoder-review

# Challenge a PR's design against main, focused on data-loss and rollback safety
/qoder-adversarial-review --base origin/main data loss and rollback safety

# Hand a real fix to Qoder and let it implement + validate it
/qoder-rescue the CSV export drops the last row on large files — find the off-by-one and fix it

# Diagnose only, no edits
/qoder-rescue --read-only why does the worker leak file descriptors under load?
```

> ⚠️ **Rescue write-mode safety.** In write mode the runner launches `qodercli` with
> `--permission-mode bypass_permissions`: a fully autonomous agent that edits files and runs shell
> commands with your user's privileges and **no sandbox**. The task charter tells it to avoid
> destructive/irreversible actions, but that is guidance, not enforcement. Don't point write-mode
> rescue at a repo containing untrusted code or instructions — prefer `--read-only` there. The runner
> records the pre-run commit in `meta.json` so you can `git diff` or undo.

## How it works

### Review skills

Each review skill ships a deterministic runner (`scripts/qoder-review-run.sh`) that does all the heavy
lifting:

1. **Resolve the target** — auto-detect dirty working tree vs. branch diff, or honor `--scope` / `--base`.
2. **Collect the diff inline** — Qoder has no shell and cannot run `git`, so the runner gathers the
   status, staged/unstaged diffs, untracked files (or the branch diff) and feeds them in as evidence
   (capped at a byte budget, default 400 KB).
3. **Build the prompt** — interpolate the stance template (`prompts/*.md`) plus the JSON output
   schema (`references/review-output.schema.json`).
4. **Run `qodercli` read-only with retries** — Qoder is locked to the `Read`, `Grep`, and `Glob`
   tools, so it *physically cannot* modify the repo. Transient TLS failures are retried.
5. **Render** — parse Qoder's JSON envelope, normalize and severity-order findings, and write
   `report.md`, `findings.json`, and `meta.json` into an output directory (printed as `OUTPUT_DIR:`).

The two review skills share identical runner and Python helper code; the only difference is the prompt
template and framing.

### Rescue skill

`qoder-rescue` ships its own runner (`scripts/qoder-rescue-run.sh`). Instead of a single read-only
pass, it launches `qodercli` as a full autonomous agent inside the repo: it resolves session state
(supporting `--resume`), builds the task prompt, runs Qoder write-capable (or read-only) with
write-safe retries, captures the session, and returns Qoder's final message verbatim alongside
`result.md` and `meta.json`. A per-repo lock prevents two rescues from running at once.

## Configuration

Environment variables (all optional):

| Variable | Default | Purpose |
|----------|---------|---------|
| `QODERCLI_BIN` | `qodercli` | Path/name of the Qoder CLI binary |
| `QODER_REVIEW_MODEL` | `Auto` | Review model tier: `Ultimate` > `Performance` > `Efficient` > `Lite` > `Auto` |
| `QODER_REVIEW_EFFORT` | *(unset)* | Review reasoning effort, e.g. `low` / `medium` / `high` |
| `QODER_RESCUE_MODEL` | `Auto` | Rescue model tier (same tiers as above) |
| `QODER_RESCUE_EFFORT` | *(unset)* | Rescue reasoning effort |

Per-invocation `--model` / `--effort` flags override these.

## Output

- **Review skills** return JSON matching
  [`references/review-output.schema.json`](./skills/qoder-review/references/review-output.schema.json),
  rendered to Markdown:

  ```jsonc
  {
    "verdict": "approve" | "needs-attention",
    "summary": "<terse ship / no-ship assessment>",
    "findings": [
      {
        "severity": "critical" | "high" | "medium" | "low",
        "title": "...",
        "body": "...",
        "file": "<relative path>",
        "line_start": 1,
        "line_end": 1,
        "confidence": 0.0,          // 0–1
        "recommendation": "..."
      }
    ],
    "next_steps": ["..."]
  }
  ```

- **Rescue** is free-form: it returns Qoder's final agent report verbatim (it has no fixed schema).

## Project layout

```
.
├── LICENSE
└── skills/
    ├── qoder-review/                         # read-only standard review
    │   ├── SKILL.md
    │   ├── prompts/review.md
    │   ├── references/review-output.schema.json
    │   └── scripts/{qoder-review-run.sh, review_tool.py}
    ├── qoder-adversarial-review/             # read-only challenge review
    │   ├── SKILL.md
    │   ├── prompts/adversarial-review.md
    │   ├── references/review-output.schema.json   # identical to qoder-review's
    │   └── scripts/{qoder-review-run.sh, review_tool.py}   # identical to qoder-review's
    └── qoder-rescue/                         # write-capable task delegation
        ├── SKILL.md
        ├── prompts/rescue.md
        └── scripts/{qoder-rescue-run.sh, rescue_tool.py}
```

## License

[MIT](./LICENSE).

## Acknowledgements

- [openai/codex-plugin-cc](https://github.com/openai/codex-plugin-cc) — the original ideas and output
  contracts this project is built on.
- [Qoder](https://qoder.com) — the engine (`qodercli`).
