#!/usr/bin/env python3
"""Deterministic ACP agent for driving coterie.nvim in a real Neovim.

Speaks ACP (JSON-RPC 2.0 over newline-delimited stdio). Every incoming and
outgoing message is appended to MOCK_ACP_LOG as JSON lines when that env var
is set.

Prompt directives
-----------------
A prompt containing [[mock:<name>]] selects scenario <name>. Scenarios load
from $MOCK_ACP_SCENARIO_DIR/<name>.json when that file exists; otherwise the
built-in scenarios below are used. Without a directive the prompt gets the
built-in "default" echo scenario.

Scenario JSON is a list of steps (or {"steps": [...]}):

  {"sleep_ms": 100}                 pause before the next step
  {"update": {...}}                 send session/update with this update object
  {"respond": {"stopReason": "x"}}  reply to session/prompt now
  {"permission": {"toolCall": {...}, "options": [...]}}
                                    send session/request_permission and wait
  {"raw": {"jsonrpc": ..., ...}}    write an arbitrary message to stdout

When the steps finish without an explicit respond, the agent replies with
{"stopReason": "end_turn"}.
"""

import json
import os
import re
import sys
import threading
import time
import uuid

LOG_PATH = os.environ.get("MOCK_ACP_LOG", "")
SCENARIO_DIR = os.environ.get(
    "MOCK_ACP_SCENARIO_DIR", os.path.join(os.path.dirname(LOG_PATH) if LOG_PATH else ".", "scenarios")
)

_out_lock = threading.Lock()
_log_lock = threading.Lock()
_pending_lock = threading.Lock()
_pending_responses = {}
_cancel_events = {}
_write_counter = {"n": 0}
_sessions = {}
_model = "mock-small"
_effort = "medium"

DEFAULT_CONFIG = [
    {
        "id": "model",
        "category": "model",
        "name": "Model",
        "currentValue": _model,
        "options": [
            {"value": "mock-small", "name": "Mock Small"},
            {"value": "mock-large", "name": "Mock Large"},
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


def log(direction, msg):
    if not LOG_PATH:
        return
    with _log_lock:
        with open(LOG_PATH, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"dir": direction, "msg": msg}, ensure_ascii=False) + "\n")
            fh.flush()


def send(msg):
    msg.setdefault("jsonrpc", "2.0")
    log("out", msg)
    line = json.dumps(msg, ensure_ascii=False)
    with _out_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def reply(req_id, result):
    send({"id": req_id, "result": result})


def error(req_id, code, message):
    send({"id": req_id, "error": {"code": code, "message": message}})


def config_options():
    return json.loads(json.dumps(DEFAULT_CONFIG))


def builtin_scenarios(prompt_text):
    return {
        "default": [
            {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Mock reply: " + prompt_text}}},
        ],
        "echo": [
            {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Echo: " + prompt_text}}},
        ],
        "thinking": [
            {"update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Pondering the request."}}},
            {"sleep_ms": 400},
            {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done thinking."}}},
        ],
        "tool": [
            {
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tool-1",
                    "kind": "execute",
                    "title": "shell",
                    "rawInput": {"command": "printf 'hello'"},
                    "status": "in_progress",
                }
            },
            {
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tool-1",
                    "status": "completed",
                    "content": [{"type": "content", "content": {"type": "text", "text": "hello"}}],
                }
            },
            {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Tool finished."}}},
        ],
        "table": [
            {
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {
                        "type": "text",
                        "text": "| Name | Description |\n| --- | --- |\n| alpha | one |\n| beta | two |\n",
                    },
                }
            },
        ],
        "markdown": [
            {
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "# Heading\n\nSome **bold** text.\n\n```lua\nlocal x = 1\n```\n"},
                }
            },
        ],
        "notification": [
            {
                "update": {
                    "sessionUpdate": "user_message_chunk",
                    "content": {
                        "type": "text",
                        "text": "<system_notification>\nThe following task has finished.\n<task>\nkind: shell\nstatus: success\ntitle: Test task\n</task>\n</system_notification>",
                    },
                }
            },
            {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Background task noticed."}}},
        ],
    }


def load_scenario(name, prompt_text):
    path = os.path.join(SCENARIO_DIR, name + ".json")
    if os.path.isfile(path):
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    else:
        scenarios = builtin_scenarios(prompt_text)
        if name not in scenarios:
            raise FileNotFoundError(name)
        data = scenarios[name]
    if isinstance(data, dict) and "steps" in data:
        data = data["steps"]
    if not isinstance(data, list):
        raise ValueError("scenario must be a list of steps")
    return data


def send_update(session_id, update):
    send({"method": "session/update", "params": {"sessionId": session_id, "update": update}})


def request_client(method, params, timeout=30.0):
    with _pending_lock:
        _write_counter["n"] += 1
        req_id = "mock-%d" % _write_counter["n"]
        ev = threading.Event()
        _pending_responses[req_id] = (ev, {})
    send({"id": req_id, "method": method, "params": params})
    ev.wait(timeout)
    with _pending_lock:
        return _pending_responses.pop(req_id, (None, {}))[1]


def run_scenario(req_id, session_id, prompt_text, scenario_name):
    try:
        steps = load_scenario(scenario_name, prompt_text)
    except Exception as exc:  # noqa: BLE001 - report scenario errors to the client log
        log("error", {"scenario": scenario_name, "error": str(exc)})
        send_update(
            session_id,
            {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Mock scenario error: " + str(exc)}},
        )
        reply(req_id, {"stopReason": "end_turn"})
        return
    responded = False
    for step in steps:
        ev = _cancel_events.get(req_id)
        if ev is not None and ev.is_set():
            if not responded:
                reply(req_id, {"stopReason": "cancelled"})
                responded = True
            return
        if "sleep_ms" in step:
            time.sleep(max(0, step["sleep_ms"]) / 1000.0)
        elif "update" in step:
            send_update(session_id, step["update"])
        elif "raw" in step:
            send(step["raw"])
        elif "permission" in step:
            request_client("session/request_permission", dict(step["permission"], sessionId=session_id))
        elif "respond" in step:
            reply(req_id, step["respond"])
            responded = True
        elif "notify" in step:
            send(step["notify"])
        else:
            log("error", {"scenario": scenario_name, "unknown_step": step})
    if not responded:
        reply(req_id, {"stopReason": "end_turn"})


def handle_prompt(req_id, params):
    session_id = params.get("sessionId", "")
    chunks = params.get("prompt") or []
    prompt_text = "\n".join(c.get("text", "") for c in chunks if isinstance(c, dict) and c.get("type") == "text")
    match = re.search(r"\[\[mock:([A-Za-z0-9_.-]+)\]\]", prompt_text)
    scenario_name = match.group(1) if match else "default"
    ev = threading.Event()
    _cancel_events[req_id] = ev
    thread = threading.Thread(target=_prompt_thread, args=(req_id, session_id, prompt_text, scenario_name, ev), daemon=True)
    thread.start()


def _prompt_thread(req_id, session_id, prompt_text, scenario_name, ev):
    try:
        run_scenario(req_id, session_id, prompt_text, scenario_name)
    finally:
        _cancel_events.pop(req_id, None)


def handle_request(msg):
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
                "agentInfo": {"name": "Mock ACP", "title": "Mock ACP Agent", "version": "0.1.0"},
                "authMethods": [],
            },
        )
    elif method == "session/new":
        session_id = "mock-" + uuid.uuid4().hex[:8]
        _sessions[session_id] = {"cwd": params.get("cwd")}
        reply(req_id, {"sessionId": session_id, "configOptions": config_options(), "availableCommands": [{"name": "plan", "description": "Switch to plan mode"}]})
    elif method == "session/prompt":
        handle_prompt(req_id, params)
    elif method == "session/cancel":
        _log_cancel(params)
        # session/cancel is a notification per ACP, but tolerate it as a request too.
        if req_id is not None:
            reply(req_id, {})
    elif method == "session/set_config_option":
        config_id = params.get("configId")
        value = params.get("value")
        for opt in DEFAULT_CONFIG:
            if opt["id"] == config_id:
                opt["currentValue"] = value
        reply(req_id, {"configOptions": config_options()})
    elif method == "session/list":
        items = []
        for sid, meta in _sessions.items():
            items.append({"sessionId": sid, "title": "Mock session", "cwd": meta.get("cwd") or "", "updatedAt": "2026-01-01T00:00:00Z"})
        reply(req_id, {"sessions": items})
    elif method in ("session/load", "session/resume"):
        session_id = params.get("sessionId") or ("mock-" + uuid.uuid4().hex[:8])
        _sessions.setdefault(session_id, {"cwd": params.get("cwd")})
        reply(req_id, {"sessionId": session_id, "configOptions": config_options()})
    elif method == "session/close":
        reply(req_id, {})
    elif method == "authenticate":
        reply(req_id, {})
    else:
        error(req_id, -32601, "method not found: " + str(method))


def _log_cancel(params):
    log("cancel", params)


def handle_notification(msg):
    method = msg.get("method")
    if method == "session/cancel":
        sid = (msg.get("params") or {}).get("sessionId")
        _log_cancel(msg.get("params") or {})
        for req_id, ev in list(_cancel_events.items()):
            ev.set()
    else:
        log("notification", msg)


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
    pid_path = os.environ.get("MOCK_ACP_PIDFILE", "")
    if pid_path:
        with open(pid_path, "w", encoding="utf-8") as fh:
            fh.write(str(os.getpid()))
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            msg = json.loads(raw)
        except Exception as exc:  # noqa: BLE001
            log("parse_error", {"line": raw, "error": str(exc)})
            continue
        log("in", msg)
        if isinstance(msg, dict) and "method" in msg:
            if "id" in msg and msg.get("id") is not None:
                handle_request(msg)
            else:
                handle_notification(msg)
        elif isinstance(msg, dict) and "id" in msg:
            handle_response(msg)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
