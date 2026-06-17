#!/usr/bin/env bash
#
# qoder-review-run.sh — deterministic runner shared by the qoder-review and
# qoder-adversarial-review skills.
#
# It drives `qodercli` as a READ-ONLY, single-shot reviewer of a git diff and
# emits a structured, severity-ordered report. It never edits anything: qoder is
# locked to the Read/Grep/Glob tools, so it physically cannot modify the repo.
#
# Pipeline:
#   1. resolve the review target (auto | working-tree | branch | --base <ref>)
#   2. collect the diff context inline (qoder has no shell, so it cannot run git)
#   3. build the prompt from this skill's template + the JSON output schema
#   4. run qodercli read-only with retries (TLS to the endpoint is flaky)
#   5. extract + normalize the structured findings and render Markdown
#
# Outputs are written under --out-dir: prompt.txt, raw.json, qoder.stderr,
# review_input.md, findings.json, report.md, meta.json. The rendered report is
# also printed to stdout.
#
# Usage:
#   qoder-review-run.sh --kind <review|adversarial> [options]
# Options:
#   --kind <review|adversarial>   Which review stance (default: review)
#   --review-name <name>          Display name (default derived from --kind)
#   --scope <auto|working-tree|branch>   Target scope (default: auto)
#   --base <ref>                  Review the branch diff against <ref>
#   --focus <text>                Extra focus text (adversarial only)
#   --model <model>               qodercli model (default: Auto; env QODER_REVIEW_MODEL)
#   --effort <level>              qodercli --reasoning-effort (default: unset; env QODER_REVIEW_EFFORT)
#   --cwd <dir>                   Repo to review (default: current directory)
#   --out-dir <dir>               Where to write outputs (default: a temp dir)
#   --max-attempts <n>            qoder retry attempts (default: 4)
#   --max-diff-bytes <n>          Inline diff byte budget (default: 400000)
#   --prompt-template <file>      Override the prompt template path
#   --schema <file>               Override the output schema path
#   --quiet                       Do not print the report to stdout

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
QODER_BIN="${QODERCLI_BIN:-qodercli}"

# ---- defaults ----
KIND="review"
REVIEW_NAME=""
SCOPE="auto"
BASE_REF=""
FOCUS=""
MODEL="${QODER_REVIEW_MODEL:-Auto}"
EFFORT="${QODER_REVIEW_EFFORT:-}"
CWD="$PWD"
OUT_DIR=""
MAX_ATTEMPTS=4
MAX_DIFF_BYTES=400000
MAX_UNTRACKED_BYTES=24576
PROMPT_TEMPLATE=""
SCHEMA_FILE=""
QUIET=0

die() { echo "qoder-review: $*" >&2; exit "${2:-2}"; }
log() { [ "$QUIET" -eq 1 ] || echo "qoder-review: $*" >&2; }
# Guard value-taking options: a flag with no following value must error, not
# fall through `shift 2` (which fails silently under set -u and loops forever).
need_arg() { [ "$#" -ge 2 ] || die "missing value for option $1"; }

# ---- parse args ----
while [ $# -gt 0 ]; do
  case "$1" in
    --kind)            need_arg "$@"; KIND="$2"; shift 2;;
    --review-name)     need_arg "$@"; REVIEW_NAME="$2"; shift 2;;
    --scope)           need_arg "$@"; SCOPE="$2"; shift 2;;
    --base)            need_arg "$@"; BASE_REF="$2"; shift 2;;
    --focus)           need_arg "$@"; FOCUS="$2"; shift 2;;
    --model)           need_arg "$@"; MODEL="$2"; shift 2;;
    --effort)          need_arg "$@"; EFFORT="$2"; shift 2;;
    --cwd)             need_arg "$@"; CWD="$2"; shift 2;;
    --out-dir)         need_arg "$@"; OUT_DIR="$2"; shift 2;;
    --max-attempts)    need_arg "$@"; MAX_ATTEMPTS="$2"; shift 2;;
    --max-diff-bytes)  need_arg "$@"; MAX_DIFF_BYTES="$2"; shift 2;;
    --prompt-template) need_arg "$@"; PROMPT_TEMPLATE="$2"; shift 2;;
    --schema)          need_arg "$@"; SCHEMA_FILE="$2"; shift 2;;
    --quiet)           QUIET=1; shift;;
    -h|--help)         grep '^#' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    *)                 die "unknown argument: $1";;
  esac
done

case "$KIND" in
  review)
    [ -n "$REVIEW_NAME" ] || REVIEW_NAME="Review"
    [ -n "$PROMPT_TEMPLATE" ] || PROMPT_TEMPLATE="$SKILL_ROOT/prompts/review.md"
    ;;
  adversarial|adversarial-review)
    KIND="adversarial"
    [ -n "$REVIEW_NAME" ] || REVIEW_NAME="Adversarial Review"
    [ -n "$PROMPT_TEMPLATE" ] || PROMPT_TEMPLATE="$SKILL_ROOT/prompts/adversarial-review.md"
    ;;
  *) die "unsupported --kind: $KIND (use review or adversarial)";;
esac
[ -n "$SCHEMA_FILE" ] || SCHEMA_FILE="$SKILL_ROOT/references/review-output.schema.json"

command -v "$QODER_BIN" >/dev/null 2>&1 || die "qodercli not found on PATH (set QODERCLI_BIN to override)" 4
command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH" 4
[ -f "$PROMPT_TEMPLATE" ] || die "prompt template not found: $PROMPT_TEMPLATE" 4
[ -f "$SCHEMA_FILE" ] || die "schema not found: $SCHEMA_FILE" 4
TOOL_PY="$SCRIPT_DIR/review_tool.py"
[ -f "$TOOL_PY" ] || die "review_tool.py not found next to runner" 4

cd "$CWD" 2>/dev/null || die "cannot cd to --cwd: $CWD" 2

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" \
  || die "not inside a git repository (cwd: $CWD); this command reviews a git diff" 3
cd "$REPO_ROOT" || die "cannot cd to repo root: $REPO_ROOT" 2

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/qoder-${KIND}-review.XXXXXX")"
else
  mkdir -p "$OUT_DIR" || die "cannot create --out-dir: $OUT_DIR" 2
  OUT_DIR="$(cd "$OUT_DIR" && pwd)"
fi

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "OUTPUT_DIR: $OUT_DIR"

# --------------------------------------------------------------------------- #
# Target resolution (mirrors the codex plugin's git target logic)
# --------------------------------------------------------------------------- #
detect_default_branch() {
  local head candidate
  head="$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)"
  if [ -n "$head" ]; then
    # Keep the remote-qualified ref (origin/main), not the bare name (main):
    # the bare name does not resolve for merge-base in single-branch / PR
    # checkouts that never materialized a local default branch.
    echo "${head#refs/remotes/}"
    return 0
  fi
  for candidate in main master trunk; do
    if git show-ref --verify --quiet "refs/heads/$candidate"; then echo "$candidate"; return 0; fi
    if git show-ref --verify --quiet "refs/remotes/origin/$candidate"; then echo "origin/$candidate"; return 0; fi
  done
  return 1
}

STAGED_FILES="$(git diff --cached --name-only)"
UNSTAGED_FILES="$(git diff --name-only)"
UNTRACKED_FILES="$(git ls-files --others --exclude-standard)"
IS_DIRTY=0
{ [ -n "$STAGED_FILES" ] || [ -n "$UNSTAGED_FILES" ] || [ -n "$UNTRACKED_FILES" ]; } && IS_DIRTY=1

MODE=""
TARGET_LABEL=""
TARGET_BASE=""
if [ -n "$BASE_REF" ]; then
  MODE="branch"; TARGET_BASE="$BASE_REF"; TARGET_LABEL="branch diff against $BASE_REF"
elif [ "$SCOPE" = "working-tree" ]; then
  MODE="working-tree"; TARGET_LABEL="working tree diff"
elif [ "$SCOPE" = "branch" ]; then
  TARGET_BASE="$(detect_default_branch)" || die "could not detect a default branch; pass --base <ref> or --scope working-tree" 3
  MODE="branch"; TARGET_LABEL="branch diff against $TARGET_BASE"
elif [ "$SCOPE" = "auto" ]; then
  if [ "$IS_DIRTY" -eq 1 ]; then
    MODE="working-tree"; TARGET_LABEL="working tree diff"
  else
    TARGET_BASE="$(detect_default_branch)" || die "no working-tree changes and could not detect a default branch; pass --base <ref>" 3
    MODE="branch"; TARGET_LABEL="branch diff against $TARGET_BASE"
  fi
else
  die "unsupported --scope: $SCOPE (use auto, working-tree, or branch)"
fi

CURRENT_BRANCH="$(git branch --show-current 2>/dev/null)"
[ -n "$CURRENT_BRANCH" ] || CURRENT_BRANCH="HEAD"

# --------------------------------------------------------------------------- #
# Collect the review context inline
# --------------------------------------------------------------------------- #
INPUT_FILE="$OUT_DIR/review_input.md"
FILE_COUNT=0

emit_section() {  # emit_section <title> <body>
  printf '## %s\n\n' "$1"
  if [ -n "$2" ]; then printf '%s\n\n' "$2"; else printf '(none)\n\n'; fi
}

emit_untracked() {
  local rel abs size
  printf '%s\n' "$UNTRACKED_FILES" | while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    abs="$REPO_ROOT/$rel"
    if [ -d "$abs" ]; then printf '### %s\n(skipped: directory)\n\n' "$rel"; continue; fi
    if [ ! -r "$abs" ]; then printf '### %s\n(skipped: unreadable or broken symlink)\n\n' "$rel"; continue; fi
    size="$(wc -c < "$abs" 2>/dev/null | tr -d ' ')"; [ -n "$size" ] || size=0
    if [ "$size" -gt "$MAX_UNTRACKED_BYTES" ]; then
      printf '### %s\n(skipped: %s bytes exceeds %s byte limit)\n\n' "$rel" "$size" "$MAX_UNTRACKED_BYTES"; continue
    fi
    if [ "$size" -eq 0 ] || LC_ALL=C grep -Iq . "$abs" 2>/dev/null; then
      printf '### %s\n```\n' "$rel"; cat "$abs"; printf '\n```\n\n'
    else
      printf '### %s\n(skipped: binary file)\n\n' "$rel"
    fi
  done
}

NOTHING_TO_REVIEW=0
if [ "$MODE" = "working-tree" ]; then
  STATUS_TXT="$(git status --short --untracked-files=all)"
  STAGED_DIFF="$(git diff --cached --no-ext-diff --submodule=diff 2>/dev/null)"
  UNSTAGED_DIFF="$(git diff --no-ext-diff --submodule=diff 2>/dev/null)"
  FILE_COUNT="$(printf '%s\n%s\n%s\n' "$STAGED_FILES" "$UNSTAGED_FILES" "$UNTRACKED_FILES" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')"
  if [ -z "$STATUS_TXT" ] && [ -z "$STAGED_DIFF" ] && [ -z "$UNSTAGED_DIFF" ] && [ -z "$UNTRACKED_FILES" ]; then
    NOTHING_TO_REVIEW=1
  fi
  {
    emit_section "Git Status" "$STATUS_TXT"
    emit_section "Staged Diff" "$STAGED_DIFF"
    emit_section "Unstaged Diff" "$UNSTAGED_DIFF"
    printf '## Untracked Files\n\n'
    if [ -n "$UNTRACKED_FILES" ]; then emit_untracked; else printf '(none)\n\n'; fi
  } > "$INPUT_FILE"
  SUMMARY_LINE="Reviewing the working tree: $(printf '%s\n' "$STAGED_FILES" | sed '/^$/d' | wc -l | tr -d ' ') staged, $(printf '%s\n' "$UNSTAGED_FILES" | sed '/^$/d' | wc -l | tr -d ' ') unstaged, $(printf '%s\n' "$UNTRACKED_FILES" | sed '/^$/d' | wc -l | tr -d ' ') untracked file(s)."
else
  MERGE_BASE="$(git merge-base HEAD "$TARGET_BASE" 2>/dev/null)" \
    || die "could not compute merge-base between HEAD and $TARGET_BASE" 3
  RANGE="$MERGE_BASE..HEAD"
  LOG_TXT="$(git log --oneline --decorate "$RANGE" 2>/dev/null)"
  STAT_TXT="$(git diff --stat "$RANGE" 2>/dev/null)"
  BRANCH_DIFF="$(git diff --no-ext-diff --submodule=diff "$RANGE" 2>/dev/null)"
  FILE_COUNT="$(git diff --name-only "$RANGE" 2>/dev/null | sed '/^$/d' | wc -l | tr -d ' ')"
  if [ -z "$LOG_TXT" ] && [ -z "$STAT_TXT" ] && [ -z "$BRANCH_DIFF" ]; then
    NOTHING_TO_REVIEW=1
  fi
  {
    emit_section "Commit Log" "$LOG_TXT"
    emit_section "Diff Stat" "$STAT_TXT"
    emit_section "Branch Diff" "$BRANCH_DIFF"
  } > "$INPUT_FILE"
  SUMMARY_LINE="Reviewing branch $CURRENT_BRANCH against $TARGET_BASE (merge-base ${MERGE_BASE:0:12})."
fi

# Truncate if the inline context blows the byte budget (qoder cannot self-collect
# via git, so we cap rather than ask it to run commands it does not have).
TRUNCATED=false
INPUT_BYTES="$(wc -c < "$INPUT_FILE" | tr -d ' ')"
if [ "$INPUT_BYTES" -gt "$MAX_DIFF_BYTES" ]; then
  head -c "$MAX_DIFF_BYTES" "$INPUT_FILE" > "$INPUT_FILE.trunc" && mv "$INPUT_FILE.trunc" "$INPUT_FILE"
  printf '\n\n[NOTE: review context truncated at %s bytes because the change set is large. Findings may be incomplete; narrow scope with --scope working-tree or --base <ref>.]\n' "$MAX_DIFF_BYTES" >> "$INPUT_FILE"
  TRUNCATED=true
  log "context truncated at $MAX_DIFF_BYTES bytes (was $INPUT_BYTES)"
fi

COLLECTION_GUIDANCE="The full diff for this change is included below as primary evidence. You also have read-only Read, Grep, and Glob tools — use them to inspect surrounding unchanged code, callers, and definitions in the affected files when you need more context. You cannot run shell or git commands, so base every finding on the diff and the code you actually read."
if [ "$TRUNCATED" = "true" ]; then
  COLLECTION_GUIDANCE="$COLLECTION_GUIDANCE The diff below was truncated because the change set is large; treat your coverage as partial."
fi

# --------------------------------------------------------------------------- #
# Write meta.json (run facts; render merges in the parsed result later)
# --------------------------------------------------------------------------- #
write_meta() {  # write_meta <status>
  KIND="$KIND" REVIEW_NAME="$REVIEW_NAME" MODEL="$MODEL" EFFORT="$EFFORT" SCOPE="$SCOPE" \
  MODE="$MODE" TARGET_LABEL="$TARGET_LABEL" TARGET_BASE="$TARGET_BASE" \
  FOCUS="$FOCUS" ATTEMPTS="${1:-0}" STATUS_VAL="${2:-pending}" \
  FILE_COUNT="$FILE_COUNT" INPUT_BYTES="$INPUT_BYTES" TRUNCATED="$TRUNCATED" \
  STARTED_AT="$STARTED_AT" FINISHED_AT="${3:-}" OUT_DIR="$OUT_DIR" \
  REPO_ROOT="$REPO_ROOT" CURRENT_BRANCH="$CURRENT_BRANCH" META_PATH="$OUT_DIR/meta.json" \
  python3 - <<'PY'
import os, json
def b(v): return str(v).lower() == "true"
meta = {
    "kind": os.environ["KIND"],
    "review_name": os.environ["REVIEW_NAME"],
    "model": os.environ["MODEL"],
    "effort": os.environ.get("EFFORT") or None,
    "scope": os.environ["SCOPE"],
    "target": {
        "mode": os.environ["MODE"],
        "label": os.environ["TARGET_LABEL"],
        "base_ref": os.environ["TARGET_BASE"] or None,
    },
    "branch": os.environ["CURRENT_BRANCH"],
    "focus": os.environ["FOCUS"] or None,
    "attempts": int(os.environ.get("ATTEMPTS") or 0),
    "status": os.environ["STATUS_VAL"],
    "file_count": int(os.environ.get("FILE_COUNT") or 0),
    "input_bytes": int(os.environ.get("INPUT_BYTES") or 0),
    "truncated": b(os.environ.get("TRUNCATED")),
    "started_at": os.environ["STARTED_AT"],
    "finished_at": os.environ.get("FINISHED_AT") or None,
    "out_dir": os.environ["OUT_DIR"],
    "repo_root": os.environ["REPO_ROOT"],
}
with open(os.environ["META_PATH"], "w", encoding="utf-8") as fh:
    json.dump(meta, fh, indent=2)
PY
}

if [ "$NOTHING_TO_REVIEW" -eq 1 ]; then
  write_meta 0 "nothing-to-review" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  REPORT="# Qoder $REVIEW_NAME

Target: $TARGET_LABEL

Nothing to review: the $MODE target is empty. Make some changes (or pass --base <ref> / --scope) and try again."
  printf '%s\n' "$REPORT" > "$OUT_DIR/report.md"
  [ "$QUIET" -eq 1 ] || printf '%s\n' "$REPORT"
  exit 0
fi

log "$SUMMARY_LINE"
write_meta 0 "running"

# --------------------------------------------------------------------------- #
# Build the prompt
# --------------------------------------------------------------------------- #
PROMPT_FILE="$OUT_DIR/prompt.txt"
python3 "$TOOL_PY" build-prompt \
  --template "$PROMPT_TEMPLATE" \
  --input-file "$INPUT_FILE" \
  --schema "$SCHEMA_FILE" \
  --target-label "$TARGET_LABEL" \
  --focus "$FOCUS" \
  --kind "$KIND" \
  --review-name "$REVIEW_NAME" \
  --collection-guidance "$COLLECTION_GUIDANCE" \
  --out "$PROMPT_FILE" \
  || die "failed to build prompt" 2

# --------------------------------------------------------------------------- #
# Run qodercli read-only with retries (TLS to the endpoint is intermittently flaky)
# --------------------------------------------------------------------------- #
RAW_FILE="$OUT_DIR/raw.json"
ERR_FILE="$OUT_DIR/qoder.stderr"
attempt=0
final_status="failed"
while [ "$attempt" -lt "$MAX_ATTEMPTS" ]; do
  attempt=$((attempt + 1))
  log "running qodercli (model=$MODEL${EFFORT:+, effort=$EFFORT}) attempt $attempt/$MAX_ATTEMPTS"
  # --reasoning-effort must come BEFORE the variadic --tools, or it gets
  # swallowed as a tool name. -p terminates --tools and selects stdin input.
  qoder_args=(-m "$MODEL" --permission-mode dont_ask -o json)
  [ -n "$EFFORT" ] && qoder_args+=(--reasoning-effort "$EFFORT")
  qoder_args+=(--tools Read Grep Glob -p)
  "$QODER_BIN" "${qoder_args[@]}" < "$PROMPT_FILE" > "$RAW_FILE" 2> "$ERR_FILE"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log "qodercli exited $rc: $(head -c 200 "$ERR_FILE" | tr '\n' ' ')"
  else
    check_msg="$(python3 "$TOOL_PY" check --raw "$RAW_FILE")"
    check_rc=$?
    if [ "$check_rc" -eq 0 ]; then
      final_status="completed"; break
    elif [ "$check_rc" -eq 2 ]; then
      log "fatal qoder error: $check_msg"
      final_status="fatal"; break
    else
      log "transient result, will retry: $check_msg"
    fi
  fi
  if [ "$attempt" -lt "$MAX_ATTEMPTS" ]; then
    sleep "$((attempt * 2))"
  fi
done

write_meta "$attempt" "$final_status" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# --------------------------------------------------------------------------- #
# Render
# --------------------------------------------------------------------------- #
RENDER_ARGS=(render --raw "$RAW_FILE" --out-dir "$OUT_DIR"
  --review-name "$REVIEW_NAME" --target-label "$TARGET_LABEL")
if [ "$QUIET" -eq 1 ]; then
  python3 "$TOOL_PY" "${RENDER_ARGS[@]}" > /dev/null
  render_rc=$?
else
  python3 "$TOOL_PY" "${RENDER_ARGS[@]}"
  render_rc=$?
fi

if [ "$render_rc" -ne 0 ]; then
  exit 1
fi
exit 0
