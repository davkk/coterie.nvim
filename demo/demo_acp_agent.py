#!/usr/bin/env python3
"""Deterministic ACP agent for recording the coterie.nvim README demo.

It speaks ACP (JSON-RPC 2.0 over newline-delimited stdio) and answers a small,
fixed set of prompts with realistic tool calls, streamed Markdown, an inline
question, and rewind support. No network or model is involved, so the demo
recording is reproducible.

Usage:
    python3 demo/demo_acp_agent.py [--agent "Agent A"] [--effort medium]
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

_agent_name = "Agent A"
_model = "fast"
_effort = "medium"

_out_lock = threading.Lock()
_pending_lock = threading.Lock()
_pending_responses = {}
_cancel_events = {}
_sessions = {}
_client_request_seq = {"n": 0}


def send(msg):
    msg.setdefault("jsonrpc", "2.0")
    line = json.dumps(msg, ensure_ascii=False)
    with _out_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def reply(req_id, result):
    send({"id": req_id, "result": result})


def send_update(session_id, update):
    send({"method": "session/update", "params": {"sessionId": session_id, "update": update}})


def pause(ms):
    time.sleep(max(0, ms) / 1000.0)


def config_options():
    return [
        {
            "id": "model",
            "category": "model",
            "name": "Model",
            "currentValue": _model,
            "options": [
                {"value": "fast", "name": "Fast"},
                {"value": "pro", "name": "Pro"},
            ],
        },
        {
            "id": "effort",
            "category": "thought_level",
            "name": "Effort",
            "currentValue": _effort,
            "options": [
                {"value": "low", "name": "Low"},
                {"value": "medium", "name": "Medium"},
                {"value": "high", "name": "High"},
            ],
        },
    ]


def stream_text(session_id, text, delay_ms=20, chunk_size=14):
    """Send agent text in small chunks so the transcript visibly streams."""
    pos = 0
    while pos < len(text):
        end = min(len(text), pos + chunk_size)
        newline = text.find("\n", end, min(len(text), end + 14))
        if newline != -1:
            end = newline + 1
        send_update(
            session_id,
            {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text[pos:end]},
            },
        )
        pos = end
        pause(delay_ms)


def tool(session_id, tool_id, kind, title, raw_input, delay_ms, result=None, diff=None):
    send_update(
        session_id,
        {
            "sessionUpdate": "tool_call",
            "toolCallId": tool_id,
            "kind": kind,
            "title": title,
            "rawInput": raw_input,
            "status": "in_progress",
        },
    )
    pause(delay_ms)
    update = {
        "sessionUpdate": "tool_call_update",
        "toolCallId": tool_id,
        "status": "completed",
    }
    if diff is not None:
        update["content"] = [{"type": "diff", "path": diff["path"], "oldText": diff["old"], "newText": diff["new"]}]
    elif result is not None:
        update["content"] = [{"type": "content", "content": {"type": "text", "text": result}}]
    send_update(session_id, update)


def send_client_request(method, params):
    with _pending_lock:
        _client_request_seq["n"] += 1
        req_id = "demo-%d" % _client_request_seq["n"]
        ev = threading.Event()
        box = {}
        _pending_responses[req_id] = (ev, box)
    send({"id": req_id, "method": method, "params": params})
    return req_id, ev, box


def wait_client_response(req_id, ev, box, timeout=120.0):
    ev.wait(timeout)
    with _pending_lock:
        _pending_responses.pop(req_id, None)
    return box.get("result") or {}


def cursor_for_turn(session_id, index):
    cursor_id = "%s-cursor-%d" % (session_id, index)
    send_update(
        session_id,
        {
            "sessionUpdate": "cursor_update",
            "cursorId": cursor_id,
            "anchor": {"type": "user_message", "position": "after"},
            "capabilities": {"rewind": {}},
        },
    )
    return cursor_id


def scenario_retry(session_id, prompt_text):
    lower = prompt_text.lower()
    default = "default" in lower or "4 attempts" in lower
    tool(
        session_id,
        "read-http",
        "read",
        "read lua/http.lua",
        {"path": "lua/http.lua"},
        180,
        result=(
            "local M = {}\n\n"
            "function M.request(opts)\n"
            "  return do_request(opts)\n"
            "end\n\n"
            "return M"
        ),
    )
    tool(
        session_id,
        "edit-http",
        "edit",
        "edit lua/http.lua",
        {"path": "lua/http.lua"},
        160,
        diff={
            "path": "lua/http.lua",
            "old": "local function request(opts)\n  return do_request(opts)\nend",
            "new": (
                "local function request(opts)\n"
                "  return retry(function()\n"
                "    return do_request(opts)\n"
                "  end, opts.retry)\n"
                "end"
            ),
        },
    )
    tool(
        session_id,
        "test-http",
        "execute",
        "run tests",
        {"command": "make test"},
        900,
        result="42 passed in 0.84s",
    )
    if default:
        lead = "Updated **retry with backoff**: default **4 attempts**.\n\n"
    elif "fix" in lower:
        lead = "Fixed **retry with backoff** in `lua/http.lua`.\n\n"
    else:
        lead = "Implemented **retry with backoff** in `lua/http.lua`.\n\n"
    if "fix" in lower:
        body = (
            lead
            + "- Added `retry(fn, opts)` with exponential backoff and jitter\n"
            + "- Wired it into `client.request` for 429 and 5xx responses\n"
            + "- Added tests in `tests/http_spec.lua`: **42 passed**\n\n"
        )
    else:
        body = lead
    stream_text(
        session_id,
        body
        + "```lua\n"
        + "local res = retry(function()\n"
        + "  return client.request(url)\n"
        + "end, { attempts = %s })\n" % ("4" if default else "3")
        + "```\n",
    )


def scenario_tests(session_id, prompt_text):
    tool(
        session_id,
        "read-tests",
        "read",
        "read tests/http_spec.lua",
        {"path": "tests/http_spec.lua"},
        200,
        result='describe("request", function()\n  it("retries transient errors", function()\n    ...\n  end)\nend)',
    )
    req_id, ev, box = send_client_request(
        "elicitation/create",
        {
            "sessionId": session_id,
            "mode": "form",
            "message": "One choice before I write the tests:",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "attempts": {
                        "type": "integer",
                        "title": "Default retry attempts",
                        "description": "Used when callers do not pass opts.attempts.",
                        "minimum": 1,
                        "maximum": 10,
                    }
                },
                "required": ["attempts"],
            },
        },
    )
    response = wait_client_response(req_id, ev, box)
    attempts = (response.get("content") or {}).get("attempts") or 4
    pause(180)
    tool(
        session_id,
        "edit-tests",
        "edit",
        "edit tests/http_spec.lua",
        {"path": "tests/http_spec.lua"},
        200,
        diff={
            "path": "tests/http_spec.lua",
            "old": 'it("retries transient errors", function()\n  assert.equals(3, run_with_retry())\nend)',
            "new": (
                'it("retries transient errors", function()\n'
                "  assert.equals(%s, run_with_retry())\n"
                "end)"
            )
            % attempts,
        },
    )
    tool(
        session_id,
        "test-suite",
        "execute",
        "run tests",
        {"command": "make test"},
        1400,
        result="45 passed in 0.91s",
    )
    stream_text(
        session_id,
        "Added tests for **429**, **503**, and timeouts in `tests/http_spec.lua`.\n\n"
        "The default is now **%s attempts**; all **45 tests** pass." % attempts,
    )


def scenario_changelog(session_id, prompt_text):
    tool(
        session_id,
        "edit-changelog",
        "edit",
        "edit CHANGELOG.md",
        {"path": "CHANGELOG.md"},
        320,
        diff={
            "path": "CHANGELOG.md",
            "old": "## Unreleased\n\n",
            "new": (
                "## Unreleased\n\n"
                "- Add retry with exponential backoff to `http.request`\n"
            ),
        },
    )
    if "mention" in prompt_text.lower() or "default" in prompt_text.lower():
        text = (
            "Updated `CHANGELOG.md` under **Unreleased** and noted the new "
            "configurable retry default."
        )
    else:
        text = "Updated `CHANGELOG.md` under **Unreleased** with the retry helper."
    stream_text(session_id, text)


def scenario_handoff(session_id, prompt_text):
    stream_text(
        session_id,
        "# Retry helper handoff\n\n"
        "## Goal\n"
        "Add a retry helper to `lua/http.lua`, cover it with tests, and record it in `CHANGELOG.md`.\n\n"
        "## Done\n"
        "- `retry(fn, opts)` uses exponential backoff and jitter for 429 and 5xx.\n"
        "- Tests in `tests/http_spec.lua` cover 429, 503, and timeouts. 45 pass.\n"
        "- `CHANGELOG.md` has an entry under Unreleased with the default of 4 attempts.\n\n"
        "## Next\n"
        "Summarize the changes for the user.",
        delay_ms=18,
        chunk_size=16,
    )


def scenario_summary(session_id, prompt_text):
    if "end of handoff" in prompt_text.lower():
        lead = "Picked up the handoff. Here is the thread so far:"
    else:
        lead = "Here is the thread so far:"
    stream_text(
        session_id,
        lead + "\n\n"
        "- `retry(fn, opts)` wraps `client.request` with exponential backoff\n"
        "- Tests cover 429, 503, and timeouts\n"
        "- `CHANGELOG.md` has an entry under **Unreleased**",
    )


def scenario_doc(session_id, prompt_text):
    stream_text(
        session_id,
        "Documented `M.request`:\n\n"
        "- retries `429` and `5xx` with exponential backoff and jitter\n"
        "- accepts `opts.retry.attempts` (default **4**)",
    )


def call_client(script):
    client = os.environ.get("COTERIE_CLIENT") or str(
        Path(__file__).resolve().parent.parent / "scripts" / "coterie.lua"
    )
    nvim = shutil.which("nvim") or "nvim"
    proc = subprocess.run(
        [nvim, "-l", client],
        input=script,
        text=True,
        capture_output=True,
        timeout=60,
        env=os.environ.copy(),
    )
    output = (proc.stdout or "").strip()
    if proc.returncode != 0 or not output:
        output = (proc.stderr or output or "no response").strip()
    return output


def scenario_parallel(session_id, prompt_text):
    script = (
        'local baseline = launch_agent { name = "baseline", harness = "agent-b", '
        'prompt = "Review the retry helper and list one risk." }\n'
        'local candidate = launch_agent { name = "candidate", harness = "agent-b", '
        'prompt = "Propose a stronger test for the retry helper." }\n'
        "return { baseline = baseline, candidate = candidate }\n"
    )
    command = "nvim -l \"$COTERIE_CLIENT\" <<'LUA'\n" + script + "LUA"
    send_update(
        session_id,
        {
            "sessionUpdate": "tool_call",
            "toolCallId": "code-mode-workers",
            "kind": "execute",
            "title": "run Lua: launch background workers",
            "rawInput": {"command": command},
            "status": "in_progress",
        },
    )
    pause(300)
    output = call_client(script)
    send_update(
        session_id,
        {
            "sessionUpdate": "tool_call_update",
            "toolCallId": "code-mode-workers",
            "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": output}}],
        },
    )
    stream_text(
        session_id,
        "Started two background workers.\n\n"
        "- `baseline` is reviewing the retry helper\n"
        "- `candidate` is drafting a stronger test\n\n"
        "Put the cursor on a link and press `gf` to read its transcript.",
    )


def scenario_review(session_id, prompt_text):
    stream_text(
        session_id,
        "Reviewed `retry(fn, opts)`.\n\n"
        "- Cap total backoff so a high `attempts` value cannot stall a request\n"
        "- Apply jitter per attempt, not once for the whole retry loop",
    )


def scenario_testidea(session_id, prompt_text):
    stream_text(
        session_id,
        "Stronger test for `tests/http_spec.lua`:\n\n"
        "```lua\n"
        "it('stops after 4 attempts', function()\n"
        "  assert.equals(4, calls)\n"
        "  assert.is_true(saw_error)\n"
        "end)\n"
        "```",
    )


def run_turn(req_id, session_id, prompt_text, cursor_id):
    lower = prompt_text.lower()
    if "write a handoff document" in lower:
        scenario_handoff(session_id, prompt_text)
    elif "launch two workers" in lower or "parallel" in lower:
        scenario_parallel(session_id, prompt_text)
    elif "review the retry helper" in lower:
        scenario_review(session_id, prompt_text)
    elif "stronger test for the retry helper" in lower:
        scenario_testidea(session_id, prompt_text)
    elif "document this" in lower:
        scenario_doc(session_id, prompt_text)
    elif "tests for the retry helper" in lower:
        scenario_tests(session_id, prompt_text)
    elif "summarize" in lower or "summary" in lower:
        scenario_summary(session_id, prompt_text)
    elif "changelog" in lower:
        scenario_changelog(session_id, prompt_text)
    elif "retry helper" in lower:
        scenario_retry(session_id, prompt_text)
    else:
        stream_text(
            session_id,
            "Ready. Ask for a retry helper, tests, or a changelog entry.",
        )
    reply(req_id, {"stopReason": "end_turn"})


def handle_prompt(req_id, params):
    session_id = params.get("sessionId", "")
    chunks = params.get("prompt") or []
    prompt_text = "\n".join(
        c.get("text", "") for c in chunks if isinstance(c, dict) and c.get("type") == "text"
    )
    session = _sessions.setdefault(session_id, {"turns": 0})
    session["turns"] += 1
    cursor_id = cursor_for_turn(session_id, session["turns"])
    ev = threading.Event()
    _cancel_events[req_id] = ev

    def worker():
        try:
            run_turn(req_id, session_id, prompt_text, cursor_id)
        finally:
            _cancel_events.pop(req_id, None)

    threading.Thread(target=worker, daemon=True).start()


def handle_request(msg):
    global _model, _effort
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        reply(
            req_id,
            {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": True,
                    "promptCapabilities": {"image": True, "audio": False, "embeddedContext": False},
                    "sessionCapabilities": {"resume": {}, "list": {}, "close": {}},
                },
                "agentInfo": {
                    "name": _agent_name,
                    "title": _agent_name,
                    "version": "1.0.0",
                },
                "authMethods": [],
            },
        )
    elif method == "session/new":
        session_id = "demo-" + uuid.uuid4().hex[:8]
        _sessions[session_id] = {"cwd": params.get("cwd"), "turns": 0}
        reply(
            req_id,
            {
                "sessionId": session_id,
                "configOptions": config_options(),
                "availableCommands": [
                    {"name": "plan", "description": "Switch to plan mode"},
                    {"name": "review", "description": "Review the current diff"},
                ],
            },
        )
    elif method == "session/prompt":
        handle_prompt(req_id, params)
    elif method == "session/cancel":
        for ev in list(_cancel_events.values()):
            ev.set()
        if req_id is not None:
            reply(req_id, {})
    elif method == "session/set_config_option":
        config_id = params.get("configId")
        value = params.get("value")
        if config_id == "model":
            _model = value
        elif config_id == "effort":
            _effort = value
        pause(700)
        reply(req_id, {"configOptions": config_options()})
    elif method == "session/rewind":
        cursor_id = params.get("cursorId")
        reply(req_id, {"cursorId": cursor_id})
        send_update(
            params.get("sessionId", ""),
            {"sessionUpdate": "session_rewound", "cursorId": cursor_id},
        )
    elif method == "session/list":
        items = [
            {
                "sessionId": sid,
                "title": "Retry helper",
                "cwd": meta.get("cwd") or "",
                "updatedAt": "2026-12-21T00:00:00Z",
            }
            for sid, meta in _sessions.items()
        ]
        reply(req_id, {"sessions": items})
    elif method in ("session/load", "session/resume"):
        session_id = params.get("sessionId") or ("demo-" + uuid.uuid4().hex[:8])
        _sessions.setdefault(session_id, {"cwd": params.get("cwd"), "turns": 0})
        reply(req_id, {"sessionId": session_id, "configOptions": config_options()})
    elif method == "session/close":
        reply(req_id, {})
    elif method == "authenticate":
        reply(req_id, {})
    else:
        send(
            {
                "id": req_id,
                "error": {"code": -32601, "message": "method not found: " + str(method)},
            }
        )


def handle_notification(msg):
    if msg.get("method") == "session/cancel":
        for ev in list(_cancel_events.values()):
            ev.set()


def handle_response(msg):
    req_id = msg.get("id")
    with _pending_lock:
        entry = _pending_responses.get(req_id)
        if entry:
            ev, box = entry
            box.update(msg)
            _pending_responses[req_id] = (ev, box)
            ev.set()


def main():
    global _agent_name, _model, _effort
    parser = argparse.ArgumentParser()
    parser.add_argument("--agent", default="Agent A")
    parser.add_argument("--effort", default="medium")
    args = parser.parse_args()
    _agent_name = args.agent
    _model = "fast"
    _effort = args.effort
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            msg = json.loads(raw)
        except Exception:
            continue
        if not isinstance(msg, dict):
            continue
        if "method" in msg:
            if msg.get("id") is not None:
                handle_request(msg)
            else:
                handle_notification(msg)
        elif "id" in msg:
            handle_response(msg)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
