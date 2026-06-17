#!/usr/bin/env python3
"""Helper for the qoder-review / qoder-adversarial-review skills.

This script is intentionally self-contained (stdlib only) so each skill can ship
its own copy. It has three subcommands, all driven by the runner shell script:

  build-prompt   Interpolate a prompt template with the collected review context
                 and the JSON output schema, writing the final prompt.

  check          Inspect a qodercli `-o json` envelope and decide whether the run
                 produced a usable structured result. Exit codes:
                   0  -> usable result (stop retrying)
                   1  -> transient/soft failure (worth retrying)
                   2  -> fatal failure (stop; do not retry)

  render         Parse the qodercli envelope, extract the structured findings,
                 normalize them, and emit a severity-ordered Markdown report.
                 Also writes findings.json and merges results into meta.json.

The structured contract mirrors the codex plugin's review-output schema:
  { verdict, summary, findings[ {severity,title,body,file,line_start,line_end,
    confidence,recommendation} ], next_steps[] }
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path

SEVERITY_RANK = {"critical": 0, "high": 1, "medium": 2, "low": 3}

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


# --------------------------------------------------------------------------- #
# Envelope + JSON extraction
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
        return json.loads(raw_text), raw_text
    except json.JSONDecodeError:
        return None, raw_text


def envelope_result_text(env) -> str:
    """The model's final text lives in `result` for qodercli's json envelope."""
    if not isinstance(env, dict):
        return ""
    result = env.get("result")
    if isinstance(result, str):
        return result
    # Some formats nest text; be defensive.
    if isinstance(result, dict):
        for key in ("text", "content", "message"):
            value = result.get(key)
            if isinstance(value, str):
                return value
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


def _loads_object(candidate: str):
    """Parse a JSON object, tolerating a single common LLM mistake: trailing
    commas before a closing brace/bracket. Returns the dict or None."""
    try:
        obj = json.loads(candidate)
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        pass
    # Strip trailing commas (e.g. `{...,}` or `[...,]`) and retry.
    relaxed = re.sub(r",(\s*[}\]])", r"\1", candidate)
    if relaxed != candidate:
        try:
            obj = json.loads(relaxed)
            return obj if isinstance(obj, dict) else None
        except json.JSONDecodeError:
            return None
    return None


def extract_json_object(text: str):
    """Extract the first top-level JSON object from `text`.

    Tries, in order: the whole string, a fenced code block, then a
    balanced-brace scan that respects strings and escapes.
    Returns (obj_or_None, error_message_or_None).
    """
    if not text or not text.strip():
        return None, "empty model output"

    stripped = text.strip()

    # 1) Whole string is JSON.
    obj = _loads_object(stripped)
    if obj is not None:
        return obj, None

    # 2) Fenced code block (```json ... ``` or ``` ... ```).
    fence = re.search(r"```(?:json|JSON)?\s*\n?(.*?)```", text, re.DOTALL)
    if fence:
        obj = _loads_object(fence.group(1).strip())
        if obj is not None:
            return obj, None

    # 3) Balanced-brace scan over each top-level '{...}' span. On a span that is
    #    brace-balanced but not valid JSON, skip PAST it (to after its closing
    #    brace) rather than re-entering it — otherwise a malformed top-level
    #    object would make us return one of its nested children by mistake.
    search_from = text.find("{")
    while search_from != -1:
        depth = 0
        in_string = False
        escape = False
        close_idx = -1
        for i in range(search_from, len(text)):
            ch = text[i]
            if in_string:
                if escape:
                    escape = False
                elif ch == "\\":
                    escape = True
                elif ch == '"':
                    in_string = False
                continue
            if ch == '"':
                in_string = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    close_idx = i
                    break
        if close_idx == -1:
            break  # no balanced closing brace remains
        obj = _loads_object(text[search_from : close_idx + 1])
        if obj is not None:
            return obj, None
        search_from = text.find("{", close_idx + 1)

    return None, "no JSON object found in model output"


# --------------------------------------------------------------------------- #
# Normalization (mirrors the codex plugin render.mjs behavior)
# --------------------------------------------------------------------------- #
def _clean_str(value, default=""):
    return value.strip() if isinstance(value, str) and value.strip() else default


def _clamp_confidence(value):
    try:
        num = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num):  # reject NaN / inf before the range checks
        return None
    if num < 0:
        return 0.0
    if num > 1:
        return 1.0
    return round(num, 3)


def _pos_int(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, int) and value > 0:
        return value
    if isinstance(value, float) and value.is_integer() and value > 0:
        return int(value)
    if isinstance(value, str) and value.strip().isdigit() and int(value) > 0:
        return int(value)
    return None


def normalize_finding(raw, index):
    src = raw if isinstance(raw, dict) else {}
    severity = _clean_str(src.get("severity"), "low").lower()
    if severity not in SEVERITY_RANK:
        severity = "low"
    line_start = _pos_int(src.get("line_start"))
    line_end = _pos_int(src.get("line_end"))
    if line_end is not None and line_start is not None and line_end < line_start:
        line_end = line_start
    if line_end is None:
        line_end = line_start
    return {
        "severity": severity,
        "title": _clean_str(src.get("title"), f"Finding {index + 1}"),
        "body": _clean_str(src.get("body"), "No details provided."),
        "file": _clean_str(src.get("file"), "unknown"),
        "line_start": line_start,
        "line_end": line_end,
        "confidence": _clamp_confidence(src.get("confidence")),
        "recommendation": _clean_str(src.get("recommendation"), ""),
    }


def normalize_result(obj):
    """Return (normalized_dict, validation_error_or_None)."""
    if not isinstance(obj, dict):
        return None, "Expected a top-level JSON object."
    verdict = _clean_str(obj.get("verdict"))
    if not verdict:
        return None, "Missing string `verdict`."
    summary = _clean_str(obj.get("summary"))
    if not summary:
        return None, "Missing string `summary`."
    findings_raw = obj.get("findings")
    if not isinstance(findings_raw, list):
        return None, "Missing array `findings`."
    next_steps_raw = obj.get("next_steps")
    if not isinstance(next_steps_raw, list):
        # Tolerate a missing next_steps; treat as empty.
        next_steps_raw = []
    findings = [normalize_finding(f, i) for i, f in enumerate(findings_raw)]
    findings.sort(key=lambda f: SEVERITY_RANK.get(f["severity"], 3))
    next_steps = [s.strip() for s in next_steps_raw if isinstance(s, str) and s.strip()]
    return {
        "verdict": verdict,
        "summary": summary,
        "findings": findings,
        "next_steps": next_steps,
    }, None


# --------------------------------------------------------------------------- #
# Rendering
# --------------------------------------------------------------------------- #
def _line_suffix(finding):
    start = finding.get("line_start")
    end = finding.get("line_end")
    if not start:
        return ""
    if not end or end == start:
        return f":{start}"
    return f":{start}-{end}"


def render_report(review_name, target_label, normalized, *, parse_error=None,
                  raw_text="", truncated=False):
    lines = [f"# Qoder {review_name}", ""]
    lines.append(f"Target: {target_label}")

    if normalized is None:
        lines.append("")
        lines.append("Qoder did not return a valid structured review.")
        lines.append("")
        lines.append(f"- Parse error: {parse_error or 'unknown error'}")
        if raw_text.strip():
            lines.append("")
            lines.append("Raw model output:")
            lines.append("")
            lines.append("```text")
            lines.append(raw_text.strip())
            lines.append("```")
        return "\n".join(lines).rstrip() + "\n"

    lines.append(f"Verdict: {normalized['verdict']}")
    lines.append("")
    lines.append(normalized["summary"])
    lines.append("")

    findings = normalized["findings"]
    if not findings:
        lines.append("No material findings.")
    else:
        lines.append(f"Findings ({len(findings)}):")
        for f in findings:
            conf = f.get("confidence")
            conf_str = f" — confidence {conf:.2f}" if isinstance(conf, float) else ""
            lines.append(f"- [{f['severity']}] {f['title']} ({f['file']}{_line_suffix(f)}){conf_str}")
            lines.append(f"  {f['body']}")
            if f["recommendation"]:
                lines.append(f"  Recommendation: {f['recommendation']}")

    if normalized["next_steps"]:
        lines.append("")
        lines.append("Next steps:")
        for step in normalized["next_steps"]:
            lines.append(f"- {step}")

    if truncated:
        lines.append("")
        lines.append("> Note: the review context was truncated because the change set is large; "
                     "findings may be incomplete. Narrow the scope and re-run for full coverage.")

    return "\n".join(lines).rstrip() + "\n"


# --------------------------------------------------------------------------- #
# Subcommands
# --------------------------------------------------------------------------- #
def cmd_build_prompt(args):
    template = Path(args.template).read_text(encoding="utf-8", errors="replace")
    # errors="replace": the runner caps the inline diff with a raw byte count,
    # which can split a multibyte UTF-8 sequence; tolerate it rather than crash.
    review_input = Path(args.input_file).read_text(encoding="utf-8", errors="replace")
    schema_text = ""
    if args.schema:
        schema_obj = json.loads(Path(args.schema).read_text(encoding="utf-8"))
        schema_text = json.dumps(schema_obj, indent=2)

    focus = args.focus.strip() if args.focus else ""
    user_focus = focus if focus else "No extra focus provided."

    # Replace known tokens in a fixed order; REVIEW_INPUT goes last and is never
    # re-scanned, so a diff that happens to contain "{{...}}" is left intact.
    replacements = [
        ("{{REVIEW_KIND}}", args.kind or ""),
        ("{{REVIEW_NAME}}", args.review_name or ""),
        ("{{TARGET_LABEL}}", args.target_label or ""),
        ("{{USER_FOCUS}}", user_focus),
        ("{{REVIEW_COLLECTION_GUIDANCE}}", args.collection_guidance or ""),
        ("{{OUTPUT_SCHEMA}}", schema_text),
    ]
    out = template
    for token, value in replacements:
        out = out.replace(token, value)
    out = out.replace("{{REVIEW_INPUT}}", review_input)

    Path(args.out).write_text(out, encoding="utf-8")
    return 0


def cmd_check(args):
    env, raw_text = load_envelope(Path(args.raw))
    if env is None:
        if not raw_text:
            print("transient: empty or missing envelope")
            return 1
        print("transient: unparseable envelope")
        return 1

    is_error = env.get("is_error")
    error_text = envelope_error_text(env)
    if is_error is True or env.get("subtype") not in (None, "success"):
        # Check transient markers FIRST: TLS/network flakiness is the dominant
        # failure here, and we would rather over-retry than stop on a retryable
        # error that merely happens to contain a fatal-looking substring.
        if any(p in error_text for p in TRANSIENT_PATTERNS):
            print(f"transient: {error_text[:200]}")
            return 1
        if any(p in error_text for p in FATAL_PATTERNS):
            print(f"fatal: {error_text[:200]}")
            return 2
        # Default unknown errors to transient so TLS flakiness gets retried.
        print(f"transient: {error_text[:200]}")
        return 1

    result_text = envelope_result_text(env)
    obj, extract_err = extract_json_object(result_text)
    if obj is None:
        # A clean run that produced no JSON object: retry a couple of times
        # (model variance) before giving up.
        print(f"transient: {extract_err}")
        return 1

    _, validation_err = normalize_result(obj)
    if validation_err:
        print(f"transient: {validation_err}")
        return 1

    print("ok")
    return 0


def cmd_render(args):
    env, raw_text = load_envelope(Path(args.raw))
    review_name = args.review_name
    target_label = args.target_label
    out_dir = Path(args.out_dir)

    meta = {}
    meta_path = out_dir / "meta.json"
    if meta_path.exists():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            meta = {}
    truncated = bool(meta.get("truncated"))

    normalized = None
    parse_error = None
    model_output = ""

    if env is None:
        parse_error = "qoder did not return a parseable JSON envelope"
        model_output = raw_text
    elif env.get("is_error") is True or env.get("subtype") not in (None, "success"):
        parse_error = (envelope_error_text(env) or "qoder reported an error")[:500]
        model_output = envelope_result_text(env)
    else:
        model_output = envelope_result_text(env)
        obj, extract_err = extract_json_object(model_output)
        if obj is None:
            parse_error = extract_err
        else:
            normalized, validation_err = normalize_result(obj)
            if validation_err:
                normalized = None
                parse_error = validation_err

    report = render_report(
        review_name,
        target_label,
        normalized,
        parse_error=parse_error,
        raw_text=model_output,
        truncated=truncated,
    )

    # Write machine-readable findings.
    findings_payload = {
        "review_name": review_name,
        "target_label": target_label,
        "ok": normalized is not None,
        "parse_error": parse_error,
    }
    if normalized is not None:
        findings_payload.update(normalized)
    (out_dir / "findings.json").write_text(
        json.dumps(findings_payload, indent=2), encoding="utf-8"
    )
    (out_dir / "report.md").write_text(report, encoding="utf-8")

    # Merge result facts into meta.json.
    meta["status"] = "completed" if normalized is not None else "parse-error"
    meta["verdict"] = normalized["verdict"] if normalized else None
    meta["summary"] = normalized["summary"] if normalized else None
    meta["findings_count"] = len(normalized["findings"]) if normalized else 0
    meta["parse_error"] = parse_error
    meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")

    sys.stdout.write(report)
    # Exit nonzero on parse failure so the runner surfaces a failing status.
    return 0 if normalized is not None else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description="qoder review helper")
    sub = parser.add_subparsers(dest="command", required=True)

    bp = sub.add_parser("build-prompt")
    bp.add_argument("--template", required=True)
    bp.add_argument("--input-file", required=True)
    bp.add_argument("--schema", default="")
    bp.add_argument("--target-label", default="")
    bp.add_argument("--focus", default="")
    bp.add_argument("--kind", default="")
    bp.add_argument("--review-name", default="")
    bp.add_argument("--collection-guidance", default="")
    bp.add_argument("--out", required=True)
    bp.set_defaults(func=cmd_build_prompt)

    ck = sub.add_parser("check")
    ck.add_argument("--raw", required=True)
    ck.set_defaults(func=cmd_check)

    rd = sub.add_parser("render")
    rd.add_argument("--raw", required=True)
    rd.add_argument("--out-dir", required=True)
    rd.add_argument("--review-name", default="Review")
    rd.add_argument("--target-label", default="")
    rd.set_defaults(func=cmd_render)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
