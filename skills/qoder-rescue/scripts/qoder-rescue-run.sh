#!/usr/bin/env bash
#
# qoder-rescue-run.sh — deterministic runner for the qoder-rescue skill.
#
# This is the qoder-powered counterpart of the codex plugin's `/codex:rescue`
# (github.com/openai/codex-plugin-cc). It delegates a substantial engineering task
# — an investigation, an explicit fix, or a continuation of earlier rescue work —
# to `qodercli` running as a full, autonomous agent IN the target repository, and
# returns qodercli's final message verbatim.
#
# Unlike the qoder-review skills (which lock qodercli to Read/Grep/Glob), rescue is
# WRITE-CAPABLE by default: qodercli can edit files and run commands to investigate
# and validate the fix. Pass --read-only to restrict it to a diagnosis-only pass.
#
# Two subcommands:
#   resume-candidate   Print JSON describing whether a resumable rescue thread
#                      exists for this repo (drives the SKILL's continue-vs-new ask).
#                      Does not invoke qodercli.
#   task               Run (or resume) a rescue task. This is the default.
#
# Thread resume: qodercli persists sessions natively. After each run we capture the
# `session_id` from its `-o json` envelope and store it as this repository's latest
# rescue thread; --resume continues it via `qodercli --resume=<id>`.
#
# Write-mode retry safety: TLS to the inference endpoint is intermittently flaky, so
# transient failures are retried — BUT a write run is only retried when we can prove
# the agent did no work yet (no session id captured AND the working tree still
# matches its pre-run fingerprint). A mid-run drop emits no terminal envelope, so the
# session id alone is unreliable; the tree fingerprint is the real guard. Otherwise
# we stop ("interrupted") so retrying can't double-apply edits.
#
# Outputs are written under --out-dir: prompt.txt, task.txt, raw.json, qoder.stderr,
# result.md, meta.json. The verbatim result is also printed to stdout.
#
# Usage:
#   qoder-rescue-run.sh [resume-candidate|task] [options]
# Options:
#   --task <text>            The rescue request (verbatim). May be empty with --resume.
#   --resume                 Continue this repository's latest rescue thread.
#   --fresh                  Force a new thread (mutually exclusive with --resume).
#   --read-only              Diagnosis only: lock qodercli to Read/Grep/Glob.
#   --model <model>          qodercli model (default: Auto; env QODER_RESCUE_MODEL).
#   --effort <level>         qodercli --reasoning-effort (env QODER_RESCUE_EFFORT).
#   --name <name>            Thread display name (default derived from the task).
#   --cwd <dir>              Repo to operate in (default: current directory).
#   --out-dir <dir>          Where to write outputs (default: a temp dir).
#   --max-attempts <n>       qoder retry attempts (default: 3; env QODER_RESCUE_MAX_ATTEMPTS).
#   --quiet                  Do not print the result to stdout.

set -uo pipefail
# Private by default: state.json holds resumable session ids and the output dir
# holds the task + the model's full output (which can include secrets the agent
# read while investigating). 0700 dirs / 0600 files keep them off shared hosts.
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
QODER_BIN="${QODERCLI_BIN:-qodercli}"

# ---- defaults ----
SUBCMD=""
TASK=""
RESUME=0
FRESH=0
READ_ONLY=0
MODEL="${QODER_RESCUE_MODEL:-Auto}"
EFFORT="${QODER_RESCUE_EFFORT:-}"
THREAD_NAME=""
CWD="$PWD"
OUT_DIR=""
MAX_ATTEMPTS="${QODER_RESCUE_MAX_ATTEMPTS:-3}"
QUIET=0

die() { echo "qoder-rescue: $*" >&2; exit "${2:-2}"; }
log() { [ "$QUIET" -eq 1 ] || echo "qoder-rescue: $*" >&2; }
# Guard value-taking options: a flag with no following value must error, not fall
# through `shift 2` (which fails silently under set -u and loops forever).
need_arg() { [ "$#" -ge 2 ] || die "missing value for option $1"; }

# First non-flag argument selects the subcommand (default: task).
if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then
  SUBCMD="$1"; shift
fi
[ -n "$SUBCMD" ] || SUBCMD="task"

POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --task)                 need_arg "$@"; TASK="$2"; shift 2;;
    --resume|--resume-last) RESUME=1; shift;;
    --fresh)                FRESH=1; shift;;
    --read-only|--readonly) READ_ONLY=1; shift;;
    --write)                READ_ONLY=0; shift;;
    --model|-m)             need_arg "$@"; MODEL="$2"; shift 2;;
    --effort|--reasoning-effort) need_arg "$@"; EFFORT="$2"; shift 2;;
    --name)                 need_arg "$@"; THREAD_NAME="$2"; shift 2;;
    --cwd)                  need_arg "$@"; CWD="$2"; shift 2;;
    --out-dir)              need_arg "$@"; OUT_DIR="$2"; shift 2;;
    --max-attempts)         need_arg "$@"; MAX_ATTEMPTS="$2"; shift 2;;
    --quiet)                QUIET=1; shift;;
    -h|--help)              grep '^#' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    --)                     shift; while [ $# -gt 0 ]; do POSITIONAL+=("$1"); shift; done;;
    -*)                     die "unknown argument: $1";;
    *)                      POSITIONAL+=("$1"); shift;;
  esac
done

# Trailing free text is the task when --task was not given explicitly.
if [ -z "$TASK" ] && [ "${#POSITIONAL[@]}" -gt 0 ]; then
  TASK="${POSITIONAL[*]}"
fi

case "$SUBCMD" in
  task|resume-candidate) ;;
  *) die "unknown subcommand: $SUBCMD (use task or resume-candidate)";;
esac

[ "$RESUME" -eq 1 ] && [ "$FRESH" -eq 1 ] && die "choose either --resume or --fresh, not both"
[ "$FRESH" -eq 1 ] && RESUME=0

case "$MAX_ATTEMPTS" in
  ''|*[!0-9]*) die "--max-attempts must be a positive integer";;
esac
[ "$MAX_ATTEMPTS" -ge 1 ] || die "--max-attempts must be at least 1"

command -v "$QODER_BIN" >/dev/null 2>&1 || die "qodercli not found on PATH (set QODERCLI_BIN to override)" 4
command -v python3 >/dev/null 2>&1 || die "python3 not found on PATH" 4

PROMPT_TEMPLATE="$SKILL_ROOT/prompts/rescue.md"
TOOL_PY="$SCRIPT_DIR/rescue_tool.py"
[ -f "$PROMPT_TEMPLATE" ] || die "prompt template not found: $PROMPT_TEMPLATE" 4
[ -f "$TOOL_PY" ] || die "rescue_tool.py not found next to runner" 4

cd "$CWD" 2>/dev/null || die "cannot cd to --cwd: $CWD" 2
# Git is OPTIONAL for rescue (codex's rescue task runs in any workspace; only review
# requires git). If we are in a repo, anchor on its root and enable the git-based
# safety nets (working-tree fingerprint, recovery commit). Otherwise operate in the
# given directory with those nets disabled.
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$REPO_ROOT" ]; then
  cd "$REPO_ROOT" || die "cannot cd to repo root: $REPO_ROOT" 2
  HAS_GIT=1
else
  REPO_ROOT="$(pwd -P)"
  HAS_GIT=0
fi

# --------------------------------------------------------------------------- #
# Per-repository state directory (mirrors the codex companion's state layout:
# a slug + a hash of the canonical repo path, so two repos never collide).
# --------------------------------------------------------------------------- #
REPO_REAL="$(cd "$REPO_ROOT" && pwd -P)"
SLUG="$(basename "$REPO_ROOT" | sed 's/[^a-zA-Z0-9._-][^a-zA-Z0-9._-]*/-/g; s/^-*//; s/-*$//')"
[ -n "$SLUG" ] || SLUG="workspace"
HASH="$(printf '%s' "$REPO_REAL" | python3 -c 'import sys,hashlib;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])')"
# Default to a user-private base (XDG_STATE_HOME / ~/.local/state), NOT shared
# /tmp: the path is predictable, so a world-traversable base would let a local
# user redirect writes via a pre-planted symlink or plant a resume session id.
STATE_BASE="${XDG_STATE_HOME:-${HOME:+$HOME/.local/state}}"
[ -n "$STATE_BASE" ] || STATE_BASE="${TMPDIR:-/tmp}/qoder-rescue-state"
STATE_ROOT="${QODER_RESCUE_STATE_DIR:-$STATE_BASE/qoder-rescue}"
STATE_DIR="$STATE_ROOT/$SLUG-$HASH"
STATE_FILE="$STATE_DIR/state.json"
LOCK_FILE="$STATE_DIR/current.json"
# Refuse a hijacked (symlinked) state dir before writing into it.
[ -L "$STATE_DIR" ] && die "refusing to use a symlinked state dir: $STATE_DIR" 2
mkdir -p "$STATE_DIR" 2>/dev/null || die "cannot create state dir: $STATE_DIR" 2

# --------------------------------------------------------------------------- #
# Subcommand: resume-candidate (no qodercli; just report stored state)
# --------------------------------------------------------------------------- #
if [ "$SUBCMD" = "resume-candidate" ]; then
  python3 "$TOOL_PY" resume-candidate --state-file "$STATE_FILE" --lock-file "$LOCK_FILE" --json
  exit 0
fi

# --------------------------------------------------------------------------- #
# Subcommand: task
# --------------------------------------------------------------------------- #
RESUME_ID=""
if [ "$RESUME" -eq 1 ]; then
  RESUME_ID="$(python3 "$TOOL_PY" get-resume-id --state-file "$STATE_FILE")"
  [ -n "$RESUME_ID" ] || die "no previous qoder-rescue thread found for this repository; run a fresh rescue (omit --resume)" 3
  # The id is read from state.json on a predictable path; refuse anything that is
  # not a plain token so a tampered state file cannot inject CLI arguments.
  case "$RESUME_ID" in
    *[!a-zA-Z0-9._-]*|'') die "stored resume session id is malformed; start a fresh rescue (--fresh)" 3;;
  esac
fi

# Refuse to start a second concurrent run on the same repo: two write agents on
# one working tree would race. (active_lock verifies the holder via ps, so a
# stale lock from a dead/recycled pid does not block a legitimate run.)
if python3 "$TOOL_PY" resume-candidate --state-file "$STATE_FILE" --lock-file "$LOCK_FILE" --json \
     | python3 -c 'import sys,json; sys.exit(0 if json.load(sys.stdin).get("running") else 1)' 2>/dev/null; then
  die "another qoder-rescue run is already in progress for this repository; wait for it to finish or run in a separate git worktree" 7
fi

if [ -z "$TASK" ] && [ "$RESUME" -ne 1 ]; then
  die "provide a task (what qodercli should investigate, fix, or continue) or use --resume" 2
fi

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/qoder-rescue.XXXXXX")"
else
  mkdir -p "$OUT_DIR" || die "cannot create --out-dir: $OUT_DIR" 2
  OUT_DIR="$(cd "$OUT_DIR" && pwd)"
fi
echo "OUTPUT_DIR: $OUT_DIR"

CURRENT_BRANCH="$(git branch --show-current 2>/dev/null)"
[ -n "$CURRENT_BRANCH" ] || CURRENT_BRANCH="HEAD"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Thread name + human title. On resume we leave the existing session name alone.
if [ "$RESUME" -eq 1 ]; then
  TITLE="Qoder Rescue (resume)"
else
  EXCERPT="$(printf '%s' "$TASK" | tr '\n\t' '  ' | cut -c1-56)"
  TITLE="Qoder Rescue: $EXCERPT"
  [ -n "$THREAD_NAME" ] || THREAD_NAME="Qoder Companion Task: $EXCERPT"
fi

MODE_LABEL="write"; [ "$READ_ONLY" -eq 1 ] && MODE_LABEL="read-only"
[ "$READ_ONLY" -ne 1 ] && [ "$HAS_GIT" -eq 0 ] && log "warning: $REPO_ROOT is not a git repo — write mode has no recovery commit or working-tree safety net, and transient failures will stop instead of retrying"

# Recovery baseline: the commit the working tree sat on before this run, so the
# user can review/undo edits a write run makes (the charter forbids committing).
RECOVERY_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"

# Write the run lock and initial meta.json safely (python json-escapes for us).
META_FILE="$OUT_DIR/meta.json"
QR_PID="$$" QR_EPOCH="$(date +%s)" QR_TITLE="$TITLE" QR_LOCK="$LOCK_FILE" \
QR_META="$META_FILE" QR_MODEL="$MODEL" QR_EFFORT="$EFFORT" QR_MODE="$MODE_LABEL" \
QR_RESUME="$RESUME" QR_RESUME_ID="$RESUME_ID" QR_STARTED="$STARTED_AT" \
QR_BRANCH="$CURRENT_BRANCH" QR_REPO="$REPO_ROOT" QR_OUT="$OUT_DIR" QR_HEAD="$RECOVERY_HEAD" \
python3 - <<'PY'
import os, json
def w(path, obj):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(obj, fh, indent=2); fh.write("\n")
w(os.environ["QR_LOCK"], {
    "pid": int(os.environ["QR_PID"]),
    "started_epoch": int(os.environ["QR_EPOCH"]),
    "title": os.environ.get("QR_TITLE", ""),
})
w(os.environ["QR_META"], {
    "kind": "rescue",
    "title": os.environ.get("QR_TITLE", ""),
    "model": os.environ.get("QR_MODEL") or "Auto",
    "effort": os.environ.get("QR_EFFORT") or None,
    "mode": os.environ.get("QR_MODE", "write"),
    "resume": os.environ.get("QR_RESUME") == "1",
    "resume_session_id": os.environ.get("QR_RESUME_ID") or None,
    "branch": os.environ.get("QR_BRANCH") or None,
    "repo_root": os.environ.get("QR_REPO") or None,
    "out_dir": os.environ.get("QR_OUT") or None,
    "recovery_head": os.environ.get("QR_HEAD") or None,
    "started_at": os.environ.get("QR_STARTED") or None,
    "status": "running",
})
PY
[ -f "$LOCK_FILE" ] || die "failed to write run lock" 2
# Remove the lock on every exit path (normal, error, or signal) — but only if we
# still own it, so a finishing run never deletes another run's live lock. An
# explicit INT/TERM handler makes Ctrl-C actually stop the run instead of falling
# through to a blind retry (which could double-apply edits in write mode).
cleanup_lock() {
  local owner
  owner="$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("pid",""))
except Exception: print("")' "$LOCK_FILE" 2>/dev/null)"
  [ "$owner" = "$$" ] && rm -f "$LOCK_FILE"
}
trap 'cleanup_lock' EXIT
trap 'cleanup_lock; exit 130' INT TERM

# Build the prompt: rescue charter (mode/verify/resume guidance) + verbatim task.
TASK_FILE="$OUT_DIR/task.txt"
printf '%s' "$TASK" > "$TASK_FILE"
PROMPT_FILE="$OUT_DIR/prompt.txt"
BUILD_ARGS=(build-prompt --template "$PROMPT_TEMPLATE" --task-file "$TASK_FILE" --out "$PROMPT_FILE")
[ "$READ_ONLY" -eq 1 ] && BUILD_ARGS+=(--read-only)
[ "$RESUME" -eq 1 ] && BUILD_ARGS+=(--resume)
python3 "$TOOL_PY" "${BUILD_ARGS[@]}" || die "failed to build prompt" 2

PERM_MODE="bypass_permissions"
[ "$READ_ONLY" -eq 1 ] && PERM_MODE="dont_ask"

# Content-sensitive fingerprint of the working tree. Used in write mode to tell a
# pre-work startup failure (safe to retry) from a failure after the agent edited
# files (unsafe to blind-retry: re-running could double-apply). Covers tracked
# content (diff vs HEAD) plus the set of untracked paths.
tree_snapshot() {
  # Empty (not just a hash-of-nothing) when there is no git, so the write-retry
  # guard below treats "no fingerprint available" as "cannot prove safety" and
  # stops rather than blind-retrying.
  [ "$HAS_GIT" -eq 1 ] || { printf ''; return; }
  {
    git -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>/dev/null
    git diff --no-ext-diff HEAD 2>/dev/null
  } | python3 -c 'import sys,hashlib;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null
}

# --------------------------------------------------------------------------- #
# Run qodercli with write-mode-aware retries.
# --------------------------------------------------------------------------- #
RAW_FILE="$OUT_DIR/raw.json"
ERR_FILE="$OUT_DIR/qoder.stderr"
PRE_TREE=""
[ "$READ_ONLY" -ne 1 ] && PRE_TREE="$(tree_snapshot)"
INTERRUPT_HAS_SESSION=0
attempt=0
final_status="failed"
while [ "$attempt" -lt "$MAX_ATTEMPTS" ]; do
  attempt=$((attempt + 1))
  log "running qodercli (mode=$MODE_LABEL, model=$MODEL${EFFORT:+, effort=$EFFORT}${RESUME_ID:+, resume=$RESUME_ID}) attempt $attempt/$MAX_ATTEMPTS"
  # --reasoning-effort must precede the variadic --tools, or it is swallowed as a
  # tool name. -p terminates option parsing and selects stdin input.
  qoder_args=(-m "$MODEL" --permission-mode "$PERM_MODE" -o json)
  [ -n "$EFFORT" ] && qoder_args+=(--reasoning-effort "$EFFORT")
  # `--resume=<id>` (attached form) so commander binds the id rather than leaving
  # it as a positional query.
  [ "$RESUME" -eq 1 ] && [ -n "$RESUME_ID" ] && qoder_args+=(--resume="$RESUME_ID")
  [ -n "$THREAD_NAME" ] && qoder_args+=(--name "$THREAD_NAME")
  [ "$READ_ONLY" -eq 1 ] && qoder_args+=(--tools Read Grep Glob)
  qoder_args+=(-p)
  "$QODER_BIN" "${qoder_args[@]}" < "$PROMPT_FILE" > "$RAW_FILE" 2> "$ERR_FILE"
  rc=$?

  sid="$(python3 "$TOOL_PY" session-id --raw "$RAW_FILE" 2>/dev/null)"

  # A signal-killed child (Ctrl-C/timeout) must not fall through to a retry.
  if [ "$rc" -ge 128 ]; then
    final_status="interrupted"
    [ -n "$sid" ] && INTERRUPT_HAS_SESSION=1
    log "qodercli terminated by signal (rc=$rc); stopping without retry"
    break
  fi
  [ "$rc" -ne 0 ] && log "qodercli exited $rc: $(head -c 200 "$ERR_FILE" | tr '\n' ' ')"

  check_msg="$(python3 "$TOOL_PY" check --raw "$RAW_FILE" --stderr "$ERR_FILE")"
  check_rc=$?
  if [ "$check_rc" -eq 0 ]; then
    final_status="completed"; break
  elif [ "$check_rc" -eq 2 ]; then
    final_status="fatal"; log "fatal qoder error: $check_msg"; break
  else
    # Transient failure. Read-only runs retry freely. WRITE runs may only retry if
    # we can PROVE nothing happened yet: no session id captured AND a valid pre-run
    # fingerprint that still matches the tree. Otherwise the agent may have edited
    # files (a mid-run TLS drop emits no terminal envelope, so the session id alone
    # is not enough) — stop rather than risk double-applying.
    if [ "$READ_ONLY" -ne 1 ]; then
      POST_TREE="$(tree_snapshot)"
      if [ -z "$sid" ] && [ -n "$PRE_TREE" ] && [ "$POST_TREE" = "$PRE_TREE" ]; then
        : # provably no work done yet — safe to retry
      else
        final_status="interrupted"
        [ -n "$sid" ] && INTERRUPT_HAS_SESSION=1
        log "transient failure during a write run (session=${sid:-none}, tree-changed=$([ "$POST_TREE" != "$PRE_TREE" ] && echo yes || echo no)); not retrying to avoid double-applying edits"
        break
      fi
    fi
    log "transient result, will retry: $check_msg"
  fi
  [ "$attempt" -lt "$MAX_ATTEMPTS" ] && sleep "$((attempt * 2))"
done

# --------------------------------------------------------------------------- #
# Finalize: capture session, write result.md, update state + meta, print result.
# --------------------------------------------------------------------------- #
FINAL_ARGS=(finalize --raw "$RAW_FILE" --stderr "$ERR_FILE"
  --state-file "$STATE_FILE" --meta-file "$META_FILE" --out-dir "$OUT_DIR"
  --status "$final_status" --title "$TITLE")
[ "$READ_ONLY" -eq 1 ] && FINAL_ARGS+=(--read-only)
[ "$QUIET" -eq 1 ] && FINAL_ARGS+=(--quiet)
# finalize writes result.md/state/meta and prints the verbatim result; the process
# exit code is derived from final_status below, not from finalize.
python3 "$TOOL_PY" "${FINAL_ARGS[@]}"

# Diagnostics go to stderr so the verbatim result on stdout stays uncorrupted.
if [ "$final_status" = "fatal" ]; then
  echo >&2
  echo "qoder-rescue: qodercli reported a fatal error. If this is an authentication" >&2
  echo "qoder-rescue: error, run \`qodercli login\` and retry. See $ERR_FILE for details." >&2
elif [ "$final_status" = "interrupted" ]; then
  echo >&2
  if [ "$INTERRUPT_HAS_SESSION" -eq 1 ]; then
    echo "qoder-rescue: the run was interrupted after the agent started; continue it with: /qoder-rescue --resume" >&2
  else
    echo "qoder-rescue: the run was interrupted before a resumable session was saved." >&2
    echo "qoder-rescue: review any partial edits (git status; git diff), then re-run with --fresh." >&2
  fi
fi

if [ "$READ_ONLY" -ne 1 ] && [ -n "$RECOVERY_HEAD" ] \
   && { [ "$final_status" = "completed" ] || [ "$final_status" = "interrupted" ]; }; then
  echo >&2
  echo "qoder-rescue: write mode may have edited the tree (baseline before this run: ${RECOVERY_HEAD:0:12})." >&2
  echo "qoder-rescue: review with \`git status\` / \`git diff\`; this run's edits are uncommitted." >&2
fi

case "$final_status" in
  completed)   exit 0;;
  interrupted) exit 6;;
  fatal)       exit 5;;
  *)           exit 1;;
esac
