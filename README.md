# qoder-review-skills

**Qoder-powered code-review skills for [Claude Code](https://docs.anthropic.com/en/docs/claude-code).**

English | [简体中文](./README.zh-CN.md)

A small pack of Claude Code [skills](https://docs.anthropic.com/en/docs/claude-code/skills) that
run code reviews through [**Qoder**](https://qoder.com)'s `qodercli` binary. You point a skill at
your local git changes; it drives Qoder **read-only** over the diff and returns a structured,
severity-ordered report. It never edits your code.

Two stances are included:

| Skill | What it does | Focus text |
|-------|--------------|------------|
| `qoder-review` | Standard, defect-focused review — finds real bugs, correctness errors, security issues, data-handling and error-path problems. | No |
| `qoder-adversarial-review` | Steerable **challenge** review — questions the design, approach, tradeoffs, and assumptions, and where the change could fail under real-world stress. | Yes (e.g. `auth`, `data loss`, `races`, `rollback`) |

## Inspiration

This project is inspired by — and a structural port of — OpenAI's
[**openai/codex-plugin-cc**](https://github.com/openai/codex-plugin-cc), which brings *Codex* into
Claude Code to review code and delegate tasks. `qoder-review-skills` reuses the same idea and the
same output contract, but swaps the engine: reviews are driven by **Qoder (`qodercli`)** instead of
OpenAI Codex. The runner's git-target resolution, the JSON review-output schema, and the Markdown
rendering all mirror the codex plugin's behavior so the two feel familiar side by side.

> codex-plugin-cc is licensed Apache-2.0; this project is MIT. It is an independent,
> community-built project and is not affiliated with or endorsed by OpenAI or Qoder.

## Requirements

- [`qodercli`](https://qoder.com) installed and on your `PATH` (override with `QODERCLI_BIN`)
- `python3` (standard library only — no pip installs)
- `git` and `bash`
- A git repository to review (the skills review a diff, not loose files)

## Installation

These are standard Claude Code skills. Copy each skill directory into your Claude Code skills folder:

```bash
# Personal (available in every project)
mkdir -p ~/.claude/skills
cp -R skills/qoder-review ~/.claude/skills/
cp -R skills/qoder-adversarial-review ~/.claude/skills/

# …or per-project (committed alongside a repo)
mkdir -p .claude/skills
cp -R skills/qoder-review skills/qoder-adversarial-review .claude/skills/
```

Once installed, invoke them in Claude Code as `/qoder-review` and `/qoder-adversarial-review`.

You can also run a review directly, without Claude Code:

```bash
bash skills/qoder-review/scripts/qoder-review-run.sh --kind review --cwd "$(pwd)" --scope working-tree
```

## Usage

```
/qoder-review            [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>]
/qoder-adversarial-review [--wait|--background] [--base <ref>] [--scope auto|working-tree|branch] [--model <model>] [--effort <level>] [focus ...]
```

- **`--scope`** — `auto` (default) reviews your working-tree changes if the tree is dirty, otherwise
  the branch diff; `working-tree` and `branch` force one or the other.
- **`--base <ref>`** — review the branch diff against a specific base ref (e.g. `--base origin/main`).
- **`--wait` / `--background`** — run in the foreground or as a detached background task.
- **`--model` / `--effort`** — pick the Qoder model tier and reasoning effort (see Configuration).
- **`focus ...`** *(adversarial only)* — free text that steers the review toward a specific risk area.

Examples:

```bash
# Review the current working tree, standard stance
/qoder-review

# Challenge a PR's design against main, focused on data-loss and rollback safety
/qoder-adversarial-review --base origin/main data loss and rollback safety
```

After presenting findings, the skills **stop** — they ask which issues (if any) you want fixed before
touching a single file. Auto-applying fixes from a review is intentionally forbidden.

## How it works

Each skill ships a deterministic runner (`scripts/qoder-review-run.sh`) that does all the heavy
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

The two skills share identical runner and Python helper code; the only difference is the prompt
template and framing.

## Configuration

Environment variables (all optional):

| Variable | Default | Purpose |
|----------|---------|---------|
| `QODERCLI_BIN` | `qodercli` | Path/name of the Qoder CLI binary |
| `QODER_REVIEW_MODEL` | `Auto` | Model tier: `Ultimate` > `Performance` > `Efficient` > `Lite` > `Auto` |
| `QODER_REVIEW_EFFORT` | *(unset)* | Reasoning effort, e.g. `low` / `medium` / `high` |

Per-invocation `--model` / `--effort` flags override these.

## Output schema

Reviews always return JSON matching
[`references/review-output.schema.json`](./skills/qoder-review/references/review-output.schema.json):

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

## Project layout

```
.
├── LICENSE
└── skills/
    ├── qoder-review/
    │   ├── SKILL.md                          # skill definition + usage contract
    │   ├── prompts/review.md                 # standard-review prompt template
    │   ├── references/review-output.schema.json
    │   └── scripts/
    │       ├── qoder-review-run.sh           # deterministic runner
    │       └── review_tool.py                # prompt build / envelope check / render
    └── qoder-adversarial-review/             # same structure, adversarial prompt
```

## License

[MIT](./LICENSE).

## Acknowledgements

- [openai/codex-plugin-cc](https://github.com/openai/codex-plugin-cc) — the original idea and output
  contract this project is built on.
- [Qoder](https://qoder.com) — the review engine (`qodercli`).
