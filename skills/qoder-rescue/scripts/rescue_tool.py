#!/usr/bin/env python3
"""Helper for the qoder-rescue skill.

This script is intentionally self-contained (stdlib only) so the skill can ship
its own copy. It is driven by the runner shell script and never calls git or
qodercli itself — it only manipulates files the runner hands it.

Subcommands:

  build-prompt        Interpolate the rescue charter template with mode/verify/
                      resume guidance and the verbatim user task, writing the
                      final prompt that is piped to qodercli on stdin.

  check               Inspect a qodercli `-o json` envelope and decide whether the
                      run produced a usable result. Exit codes:
                        0  -> usable result (stop retrying)
                        1  -> transient/soft failure (worth retrying)
                        2  -> fatal failure (stop; do not retry)

  session-id          Print the `session_id` from a qodercli envelope (empty if
                      none). Used by the runner's write-mode retry guard.

  get-resume-id       Print the stored resumable session id for this repository
                      (empty if none).

  resume-candidate    Print JSON describing whether a resumable rescue thread
                      exists for this repository (drives the SKILL's one-time
                      "continue vs new thread" question).

  finalize            Extract qodercli's final message + session id, write the
                      verbatim result, persist the session as the repository's
                      latest rescue thread, merge facts into meta.json, and print
                      the result to stdout.

Unlike the review skills, rescue output is free-form prose, not a JSON schema, so
there is no structured-findings contract here. `finalize` returns the model's
final message verbatim.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

# Substrings that indicate a transient/retryable failure (TLS flakiness against
# the inference endpoint is the dominant case for qodercli in this sandbox).
TRANSIENT_PATTERNS = [
    "certificate",
    "cert verification",
    "tls",
    "ssl",
    "handshake",
    "timeout",
    "timed out",
    "temporarily",
    "temporary",
    "connection reset",
    "connection refused",
    "econnreset",
    "econnrefused",
    "network",
    "socket",
    "eof",
    "overloaded",
    "rate limit",
    "too many requests",
    "try again",
    "unavailable",
    "502",
    "503",
    "504",
    "429",
    "500 internal",
]

# Substrings that indicate a fatal failure where retrying will not help.
FATAL_PATTERNS = [
    "not logged in",
    "unauthorized",
    "authentication",
    "forbidden",
    "invalid api key",
    "no such model",
    "unknown model",
    "permission denied",
    "quota exceeded",
    "insufficient_quota",
]

# How long a leftover run lock is trusted before we assume the process died
# without cleaning up (seconds). Keeps a crashed run from blocking resume forever.
LOCK_STALE_SECONDS = 6 * 60 * 60

MAX_JOBS = 20

# Mirrors the codex plugin's DEFAULT_CONTINUE_PROMPT, used when the user resumes
# a thread without supplying new task text.
DEFAULT_CONTINUE_PROMPT = (
    "Continue from the current thread state. Pick the next highest-value step and "
    "follow through until the task is resolved."
)

WRITE_MODE_GUIDANCE = (
    "You have full write access (Read, Edit, Write, Bash, and the rest of the "
    "toolset). Implement the change directly in the working tree, and run builds, "
    "tests, or other commands as needed to investigate and validate. Do NOT commit, "
    "push, force-push, rewrite history, delete unrelated files, or run other "
    "destructive or irreversible commands unless the task explicitly asks for it."
)
READONLY_MODE_GUIDANCE = (
    "You are restricted to read-only tools (Read, Grep, Glob): you cannot edit files "
    "or run commands. Investigate thoroughly and deliver a concrete, actionable "
    "diagnosis plus a specific fix plan — exact files, lines, and the changes to "
    "make — instead of applying it."
)
WRITE_VERIFY_GUIDANCE = (
    "Run the most relevant build, tests, or linters you can to confirm the change "
    "works and nothing obvious broke. If you could not verify, say so explicitly and "
    "explain why."
)
READONLY_VERIFY_GUIDANCE = (
    "You cannot run anything, so reason carefully about why your proposed change is "
    "correct and call out what could still go wrong."
)
RESUME_NOTE = (
    "<continuation>\n"
    "This run continues an earlier rescue thread in this repository. Build on the "
    "work already done rather than restarting: re-orient quickly, then take the next "
    "highest-value step through to completion.\n"
    "</continuation>\n"
)


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --------------------------------------------------------------------------- #
# Envelope helpers
# --------------------------------------------------------------------------- #
def load_envelope(raw_path: Path):
    """Return (envelope_dict_or_None, raw_text)."""
    try:
        raw_text = raw_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None, ""
    raw_text = raw_text.strip()
    if not raw_text:
        return None, ""
    try:
        obj = json.loads(raw_text)
    except json.JSONDecodeError:
        return None, raw_text
    # Coerce any parseable-but-non-object payload (a JSON list/string/number)
    # to None so every consumer can assume a dict — matches the isinstance
    # discipline in envelope_result_text / session_id / error_text below.
    return (obj if isinstance(obj, dict) else None), raw_text


def envelope_result_text(env) -> str:
    """The model's final message lives in `result` for qodercli's json envelope."""
    if not isinstance(env, dict):
        return ""
    result = env.get("result")
    if isinstance(result, str):
        return result
    if isinstance(result, dict):
        for key in ("text", "content", "message"):
            value = result.get(key)
            if isinstance(value, str):
                return value
    return ""


def envelope_session_id(env) -> str:
    if not isinstance(env, dict):
        return ""
    for key in ("session_id", "sessionId", "session"):
        value = env.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def envelope_error_text(env) -> str:
    """Collect any error-ish text from the envelope for classification."""
    if not isinstance(env, dict):
        return ""
    chunks = []
    for key in ("errors", "error", "stderr", "result", "subtype", "stop_reason"):
        value = env.get(key)
        if isinstance(value, str):
            chunks.append(value)
        elif isinstance(value, (list, dict)):
            chunks.append(json.dumps(value))
    return "\n".join(chunks).lower()


def classify_error_text(text: str) -> str:
    """Return 'transient' or 'fatal'. Transient wins on ties: TLS/network
    flakiness is the dominant failure here, and over-retrying is cheaper than
    stopping on a retryable error that merely contains a fatal-looking word."""
    lowered = text or ""
    if any(p in lowered for p in TRANSIENT_PATTERNS):
        return "transient"
    if any(p in lowered for p in FATAL_PATTERNS):
        return "fatal"
    return "transient"


def stderr_classification(stderr_path: str) -> str:
    """Classify a process-level failure (qodercli exited nonzero, often with no
    JSON at all) from its stderr text."""
    if not stderr_path:
        return "transient"
    try:
        text = Path(stderr_path).read_text(encoding="utf-8", errors="replace").lower()
    except OSError:
        return "transient"
    return classify_error_text(text)


# --------------------------------------------------------------------------- #
# State helpers
# --------------------------------------------------------------------------- #
def read_json_file(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None


def write_json_file(path: Path, payload) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def load_state(state_file: Path) -> dict:
    state = read_json_file(state_file)
    if not isinstance(state, dict):
        return {"version": 1, "last_session": None, "jobs": []}
    state.setdefault("version", 1)
    if not isinstance(state.get("jobs"), list):
        state["jobs"] = []
    if not isinstance(state.get("last_session"), dict):
        state["last_session"] = None
    return state


def pid_alive(pid) -> bool:
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # exists but owned by another user
    except OSError:
        return False
    return True


LOCK_PROC_MARKER = "qoder-rescue"


def proc_command(pid) -> str:
    """Best-effort command line for `pid` via `ps` (portable on macOS + Linux).
    Returns "" if ps is unavailable so callers can fall back to bare liveness."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return ""
    try:
        out = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            capture_output=True, text=True, timeout=3,
        )
        return out.stdout or ""
    except Exception:
        return ""


def active_lock(lock_file: Path):
    """Return the lock dict if a rescue run looks genuinely in progress, else None."""
    lock = read_json_file(lock_file)
    if not isinstance(lock, dict):
        return None
    started = lock.get("started_epoch")
    try:
        if started is not None and (time.time() - float(started)) > LOCK_STALE_SECONDS:
            return None
    except (TypeError, ValueError):
        pass
    if not pid_alive(lock.get("pid")):
        return None
    # Guard against PID reuse: if we can read the process command line and it is
    # clearly NOT a qoder-rescue run, the original run died and the OS recycled
    # the PID — treat the lock as stale. If ps is unavailable, trust pid_alive.
    cmd = proc_command(lock.get("pid"))
    if cmd and LOCK_PROC_MARKER not in cmd:
        return None
    return lock


# --------------------------------------------------------------------------- #
# Subcommands
# --------------------------------------------------------------------------- #
def cmd_build_prompt(args) -> int:
    template = Path(args.template).read_text(encoding="utf-8", errors="replace")
    read_only = bool(args.read_only)
    resume = bool(args.resume)

    if args.task_file:
        task = Path(args.task_file).read_text(encoding="utf-8", errors="replace")
    else:
        task = args.task or ""
    task = task.strip()
    if not task:
        task = DEFAULT_CONTINUE_PROMPT

    replacements = {
        "{{MODE_GUIDANCE}}": READONLY_MODE_GUIDANCE if read_only else WRITE_MODE_GUIDANCE,
        "{{VERIFY_GUIDANCE}}": READONLY_VERIFY_GUIDANCE if read_only else WRITE_VERIFY_GUIDANCE,
        "{{RESUME_NOTE}}": (RESUME_NOTE if resume else ""),
    }
    out = template
    for token, value in replacements.items():
        out = out.replace(token, value)
    # TASK goes last and is never re-scanned, so task text containing "{{...}}"
    # is left intact.
    out = out.replace("{{TASK}}", task)

    Path(args.out).write_text(out, encoding="utf-8")
    return 0


def cmd_check(args) -> int:
    env, raw_text = load_envelope(Path(args.raw))
    if env is None:
        # No parseable envelope (empty, non-JSON noise, or a non-object payload).
        # The process usually exited nonzero too; consult its stderr to tell a
        # fatal failure (auth/quota) from TLS flakiness — always, not just when
        # stdout was empty, since garbage stdout must not mask a fatal stderr.
        kind = stderr_classification(args.stderr)
        if kind == "fatal":
            print("fatal: qodercli produced no parseable output")
            return 2
        print("transient: empty or unparseable envelope")
        return 1

    is_error = env.get("is_error")
    if is_error is True or env.get("subtype") not in (None, "success"):
        error_text = envelope_error_text(env)
        kind = classify_error_text(error_text)
        print(f"{kind}: {error_text[:200]}")
        return 2 if kind == "fatal" else 1

    # Success envelope. Rescue output is free-form; an empty final message is
    # unusual but the work may still have happened, so treat success as usable
    # (finalize emits a fallback line) rather than re-running a write task.
    print("ok")
    return 0


def cmd_session_id(args) -> int:
    env, _ = load_envelope(Path(args.raw))
    print(envelope_session_id(env))
    return 0


def cmd_get_resume_id(args) -> int:
    state = load_state(Path(args.state_file))
    last = state.get("last_session") or {}
    print(last.get("session_id") or "")
    return 0


def cmd_resume_candidate(args) -> int:
    state = load_state(Path(args.state_file))
    last = state.get("last_session") or {}
    session_id = last.get("session_id") or ""

    running = active_lock(Path(args.lock_file)) if args.lock_file else None
    if running:
        payload = {
            "available": False,
            "running": True,
            "reason": f"A rescue run is already in progress ({running.get('title') or 'untitled'}).",
            "candidate": None,
        }
    elif session_id:
        payload = {
            "available": True,
            "running": False,
            "candidate": {
                "session_id": session_id,
                "title": last.get("title"),
                "summary": last.get("summary"),
                "status": last.get("status"),
                "mode": last.get("mode"),
                "updated_at": last.get("updated_at"),
            },
        }
    else:
        payload = {"available": False, "running": False, "candidate": None}

    if args.json:
        print(json.dumps(payload, indent=2))
    elif payload["available"]:
        cand = payload["candidate"]
        print(f"Resumable rescue thread found ({cand.get('status') or 'unknown'}).")
    elif payload.get("running"):
        print(payload["reason"])
    else:
        print("No resumable rescue thread found for this repository.")
    return 0


def _first_meaningful_line(text: str, fallback: str) -> str:
    for line in (text or "").splitlines():
        stripped = line.strip()
        if stripped:
            return stripped[:200]
    return fallback


def cmd_finalize(args) -> int:
    env, raw_text = load_envelope(Path(args.raw))
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    result_text = envelope_result_text(env)
    session_id = envelope_session_id(env)
    is_error = isinstance(env, dict) and (
        env.get("is_error") is True or env.get("subtype") not in (None, "success")
    )

    if result_text.strip():
        body = result_text
    elif is_error or env is None:
        detail = envelope_error_text(env) if env is not None else ""
        try:
            stderr_text = Path(args.stderr).read_text(encoding="utf-8", errors="replace").strip() if args.stderr else ""
        except OSError:
            stderr_text = ""
        body = (
            f"qoder-rescue did not get a final message back from qodercli "
            f"(status: {args.status}).\n\n"
            + (f"Details: {detail[:500]}\n" if detail else "")
            + (f"\nstderr:\n{stderr_text[-1500:]}\n" if stderr_text else "")
        ).strip()
    else:
        body = "qodercli completed but returned an empty final message."

    if not body.endswith("\n"):
        body += "\n"

    (out_dir / "result.md").write_text(body, encoding="utf-8")

    # Persist the session as this repository's latest rescue thread so a later
    # `--resume` can continue it. Even a run that failed after starting is worth
    # resuming, so we store whenever qodercli handed back a session id.
    if args.state_file and session_id:
        state_file = Path(args.state_file)
        state = load_state(state_file)
        record = {
            "session_id": session_id,
            "title": args.title or "Qoder Rescue",
            "summary": _first_meaningful_line(result_text, args.title or "Rescue task"),
            "status": args.status or "completed",
            "mode": "read-only" if args.read_only else "write",
            "out_dir": str(out_dir),
            "updated_at": now_iso(),
        }
        state["last_session"] = record
        jobs = [j for j in state.get("jobs", []) if isinstance(j, dict) and j.get("session_id") != session_id]
        jobs.insert(0, record)
        state["jobs"] = jobs[:MAX_JOBS]
        write_json_file(state_file, state)

    # Merge result facts into meta.json if the runner created one.
    if args.meta_file:
        meta_path = Path(args.meta_file)
        meta = read_json_file(meta_path) or {}
        meta["status"] = args.status
        meta["session_id"] = session_id or None
        meta["result_summary"] = _first_meaningful_line(result_text, "")
        meta["finished_at"] = now_iso()
        try:
            write_json_file(meta_path, meta)
        except OSError:
            pass

    if not args.quiet:
        sys.stdout.write(body)

    # Always succeed: result.md and state are written either way, and the runner
    # derives the process exit code from final_status (completed/interrupted/
    # fatal/failed), not from finalize. An empty-but-successful envelope is a
    # usable outcome (see cmd_check), so it must not look like a finalize failure.
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="qoder-rescue helper")
    sub = parser.add_subparsers(dest="command", required=True)

    bp = sub.add_parser("build-prompt")
    bp.add_argument("--template", required=True)
    bp.add_argument("--task", default="")
    bp.add_argument("--task-file", default="")
    bp.add_argument("--read-only", action="store_true")
    bp.add_argument("--resume", action="store_true")
    bp.add_argument("--out", required=True)
    bp.set_defaults(func=cmd_build_prompt)

    ck = sub.add_parser("check")
    ck.add_argument("--raw", required=True)
    ck.add_argument("--stderr", default="")
    ck.set_defaults(func=cmd_check)

    si = sub.add_parser("session-id")
    si.add_argument("--raw", required=True)
    si.set_defaults(func=cmd_session_id)

    gr = sub.add_parser("get-resume-id")
    gr.add_argument("--state-file", required=True)
    gr.set_defaults(func=cmd_get_resume_id)

    rc = sub.add_parser("resume-candidate")
    rc.add_argument("--state-file", required=True)
    rc.add_argument("--lock-file", default="")
    rc.add_argument("--json", action="store_true")
    rc.set_defaults(func=cmd_resume_candidate)

    fz = sub.add_parser("finalize")
    fz.add_argument("--raw", required=True)
    fz.add_argument("--stderr", default="")
    fz.add_argument("--state-file", default="")
    fz.add_argument("--meta-file", default="")
    fz.add_argument("--out-dir", required=True)
    fz.add_argument("--status", default="completed")
    fz.add_argument("--title", default="Qoder Rescue")
    fz.add_argument("--read-only", action="store_true")
    fz.add_argument("--quiet", action="store_true")
    fz.set_defaults(func=cmd_finalize)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
