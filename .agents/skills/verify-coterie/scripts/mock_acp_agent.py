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
  {"elicitation": {...}}            send elicitation/create and wait for the reply
  {"elicitation_send": {...}}       send elicitation/create without waiting
  {"elicitation_wait": {"key": ...}} wait for a pending elicitation and store it
  {"cancel_request": {"key": ...}}  send $/cancel_request for a pending request
  {"echo_response": "prefix"}       echo the last client response as agent text
  {"branch": {...}}                 run nested steps based on the last response

Elicitation config accepts message, mode, requestedSchema, sessionId, key,
cancel_after_ms, omit_mode, omit_requested_schema, and omit_session_id.
Responses are saved as ctx["last_response"] and in ctx["elicitations"][key].
Branch supports {path, equals, then, else} or {path, cases, default}.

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
_turn_lock = threading.Lock()
_pending_responses = {}
_cancel_events = {}
_write_counter = {"n": 0}
_sessions = {}
_active_turns = {}
_v2 = False
_rewind = False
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


def scenario_flag(name):
    return os.path.isfile(os.path.join(SCENARIO_DIR, name))


def steering_supported():
    return scenario_flag("steering.supported")


def steering_delay_ms():
    path = os.path.join(SCENARIO_DIR, "steering.delay_ms")
    try:
        with open(path, encoding="utf-8") as fh:
            return max(0, int(fh.read().strip()))
    except (OSError, ValueError):
        return 0


def fork_delay_ms():
    path = os.path.join(SCENARIO_DIR, "fork.delay_ms")
    try:
        with open(path, encoding="utf-8") as fh:
            return max(0, int(fh.read().strip()))
    except (OSError, ValueError):
        return 0


def mark_turn_active(session_id, req_id):
    with _turn_lock:
        _active_turns.setdefault(session_id, set()).add(req_id)


def clear_turn_active(session_id, req_id):
    with _turn_lock:
        req_ids = _active_turns.get(session_id)
        if req_ids is None:
            return
        req_ids.discard(req_id)
        if not req_ids:
            _active_turns.pop(session_id, None)


def turn_is_active(session_id):
    with _turn_lock:
        return bool(_active_turns.get(session_id))


def reply_prompt(req_id, session_id, result):
    clear_turn_active(session_id, req_id)
    save_turns(session_id)
    if _v2:
        send_update(session_id, dict(result, sessionUpdate="state_update", state="idle"))
    else:
        reply(req_id, result)


def config_options():
    options = json.loads(json.dumps(DEFAULT_CONFIG))
    if _v2:
        for opt in options:
            opt.update(configId=opt.pop("id"), type="select")
    return options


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


def save_turns(session_id):
    if LOG_PATH:
        with open(f"{LOG_PATH}.{session_id}.json", "w", encoding="utf-8") as file:
            json.dump(_sessions[session_id]["turns"], file)


def echo_user(session_id, chunks):
    message_id = uuid.uuid4().hex
    for chunk in chunks:
        send_update(session_id, {"sessionUpdate": "user_message_chunk", "messageId": message_id, "content": chunk})
    return message_id


def begin_v2_prompt(req_id, session_id, chunks):
    turns = _sessions[session_id]["turns"]
    turns.append([])
    send_update(session_id, {"sessionUpdate": "state_update", "state": "running"})
    message_id = echo_user(session_id, chunks)
    if len(turns) > 1:
        send_update(session_id, {
            "sessionUpdate": "cursor_update",
            "cursorId": "before:" + message_id,
            "anchor": {"position": "before", "type": "user_message", "messageId": message_id},
            "capabilities": {"fork": {}, "rewind": {}} if _rewind else {"fork": {}},
        })
    reply(req_id, {"messageId": message_id})


def send_update(session_id, update, replay=False):
    if _v2 and not replay and update["sessionUpdate"] not in ("state_update", "replay_complete", "session_rewound"):
        turns = _sessions[session_id]["turns"]
        if update["sessionUpdate"] == "agent_message_chunk" and "messageId" not in update:
            update = dict(update, messageId=f"answer-{len(turns)}")
        turns[-1].append(update)
    send({"method": "session/update", "params": {"sessionId": session_id, "update": update}})


def send_client_request(method, params):
    with _pending_lock:
        _write_counter["n"] += 1
        req_id = "mock-%d" % _write_counter["n"]
        ev = threading.Event()
        _pending_responses[req_id] = (ev, {})
    send({"id": req_id, "method": method, "params": params})
    return req_id


def wait_client_response(req_id, timeout=30.0):
    with _pending_lock:
        entry = _pending_responses.get(req_id)
        if not entry:
            return {}
        ev = entry[0]
    ev.wait(timeout)
    with _pending_lock:
        entry = _pending_responses.pop(req_id, None)
        if not entry:
            return {}
        return entry[1]


def request_client(method, params, timeout=30.0):
    req_id = send_client_request(method, params)
    return wait_client_response(req_id, timeout)


def get_path(value, path):
    cur = value
    for part in str(path).split("."):
        if isinstance(cur, dict):
            cur = cur.get(part)
        else:
            return None
    return cur


def elicitation_params(cfg, session_id):
    cfg = cfg if isinstance(cfg, dict) else {}
    params = {}
    if not cfg.get("omit_session_id"):
        params["sessionId"] = cfg.get("sessionId", session_id)
    if not cfg.get("omit_mode"):
        params["mode"] = cfg.get("mode", "form")
    if not cfg.get("omit_requested_schema"):
        params["requestedSchema"] = cfg.get("requestedSchema")
    if "message" in cfg:
        params["message"] = cfg["message"]
    else:
        params["message"] = "Mock question"
    extra = cfg.get("extra")
    if isinstance(extra, dict):
        params.update(extra)
    return params


def maybe_schedule_cancel(cfg, req_id):
    delay = cfg.get("cancel_after_ms") if isinstance(cfg, dict) else None
    if delay is None:
        return
    def cancel_later():
        time.sleep(max(0, delay) / 1000.0)
        send({"method": "$/cancel_request", "params": {"requestId": req_id}})
    threading.Thread(target=cancel_later, daemon=True).start()


def echo_response_text(cfg, ctx):
    raw = ctx.get("last_response") or {}
    if isinstance(cfg, str):
        return cfg + json.dumps(raw.get("result", raw), ensure_ascii=False, sort_keys=True)
    cfg = cfg if isinstance(cfg, dict) else {}
    if "template" in cfg:
        result = raw.get("result") if isinstance(raw, dict) else None
        content = result.get("content") if isinstance(result, dict) else None
        action = result.get("action") if isinstance(result, dict) else None
        text = str(cfg["template"])
        text = text.replace("{response}", json.dumps(raw, ensure_ascii=False, sort_keys=True))
        text = text.replace("{result}", json.dumps(result, ensure_ascii=False, sort_keys=True))
        text = text.replace("{content}", json.dumps(content, ensure_ascii=False, sort_keys=True))
        text = text.replace("{action}", "" if action is None else str(action))
        return text
    prefix = cfg.get("prefix", "Elicitation response: ")
    path = cfg.get("path")
    field = cfg.get("field")
    value = None
    if path:
        value = get_path(raw, path)
    elif field:
        value = get_path(raw, "result.content." + str(field))
    else:
        value = raw.get("result", raw) if isinstance(raw, dict) else raw
    return prefix + json.dumps(value, ensure_ascii=False, sort_keys=True)


def run_steps(steps, req_id, session_id, scenario_name, ctx, cancel_event, responded):
    for step in steps:
        if cancel_event is not None and cancel_event.is_set():
            if not responded[0]:
                reply_prompt(req_id, session_id, {"stopReason": "cancelled"})
                responded[0] = True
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
            reply_prompt(req_id, session_id, step["respond"])
            responded[0] = True
        elif "notify" in step:
            send(step["notify"])
        elif "elicitation" in step:
            cfg = step["elicitation"] if isinstance(step["elicitation"], dict) else {}
            req_key = cfg.get("key")
            client_req_id = send_client_request("elicitation/create", elicitation_params(cfg, session_id))
            maybe_schedule_cancel(cfg, client_req_id)
            if cfg.get("key"):
                ctx.setdefault("elicitations", {})[req_key] = client_req_id
            response = wait_client_response(client_req_id, cfg.get("timeout", 30.0))
            log("elicitation_response", response)
            ctx["last_response"] = response
            if req_key:
                ctx.setdefault("elicitations", {})[req_key] = response
        elif "elicitation_send" in step:
            cfg = step["elicitation_send"] if isinstance(step["elicitation_send"], dict) else {}
            key = cfg.get("key") or ("request-%d" % len(ctx.get("pending_elicitations", {})))
            client_req_id = send_client_request("elicitation/create", elicitation_params(cfg, session_id))
            maybe_schedule_cancel(cfg, client_req_id)
            ctx.setdefault("pending_elicitations", {})[key] = client_req_id
        elif "elicitation_wait" in step:
            cfg = step["elicitation_wait"] if isinstance(step["elicitation_wait"], dict) else {}
            key = cfg.get("key", "last")
            pending = ctx.setdefault("pending_elicitations", {})
            client_req_id = pending.pop(key, None)
            if client_req_id is None:
                response = {"error": {"code": -32000, "message": "no pending elicitation: " + str(key)}}
            else:
                response = wait_client_response(client_req_id, cfg.get("timeout", 30.0))
            log("elicitation_response", response)
            ctx["last_response"] = response
            if cfg.get("key") is not None:
                ctx.setdefault("elicitations", {})[key] = response
        elif "cancel_request" in step:
            cfg = step["cancel_request"]
            key = cfg.get("key", "last") if isinstance(cfg, dict) else str(cfg)
            pending = ctx.setdefault("pending_elicitations", {})
            client_req_id = pending.get(key)
            if client_req_id is None:
                log("error", {"scenario": scenario_name, "cancel_request_unknown": key})
            else:
                send({"method": "$/cancel_request", "params": {"requestId": client_req_id}})
        elif "echo_response" in step:
            text = echo_response_text(step["echo_response"], ctx)
            send_update(session_id, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})
        elif "branch" in step:
            cfg = step["branch"] if isinstance(step["branch"], dict) else {}
            raw = ctx.get("last_response") or {}
            value = get_path(raw, cfg.get("path", "result.action"))
            nested = None
            if "cases" in cfg:
                cases = cfg["cases"] if isinstance(cfg["cases"], dict) else {}
                if value in cases:
                    nested = cases[value]
                elif str(value) in cases:
                    nested = cases[str(value)]
                else:
                    nested = cfg.get("default") or cfg.get("else")
            elif "equals" in cfg:
                matched = value == cfg["equals"] or str(value) == str(cfg["equals"])
                nested = cfg.get("then") if matched else cfg.get("else")
            if isinstance(nested, list):
                run_steps(nested, req_id, session_id, scenario_name, ctx, cancel_event, responded)
        else:
            log("error", {"scenario": scenario_name, "unknown_step": step})
    if cancel_event is not None and cancel_event.is_set() and not responded[0]:
        reply_prompt(req_id, session_id, {"stopReason": "cancelled"})
        responded[0] = True


def run_scenario(req_id, session_id, prompt_text, scenario_name):
    try:
        steps = load_scenario(scenario_name, prompt_text)
    except Exception as exc:  # noqa: BLE001
        log("error", {"scenario": scenario_name, "error": str(exc)})
        send_update(
            session_id,
            {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Mock scenario error: " + str(exc)}},
        )
        reply_prompt(req_id, session_id, {"stopReason": "end_turn"})
        return
    cancel_event = _cancel_events.get(req_id)
    ctx = {"elicitations": {}, "pending_elicitations": {}, "last_response": None}
    responded = [False]
    run_steps(steps, req_id, session_id, scenario_name, ctx, cancel_event, responded)
    if not responded[0]:
        reply_prompt(req_id, session_id, {"stopReason": "end_turn"})


def handle_prompt(req_id, params):
    session_id = params.get("sessionId", "")
    chunks = params.get("prompt") or []
    prompt_text = "\n".join(c.get("text", "") for c in chunks if isinstance(c, dict) and c.get("type") == "text")
    match = re.search(r"\[\[mock:([A-Za-z0-9_.-]+)\]\]", prompt_text)
    scenario_name = match.group(1) if match else "default"
    ev = threading.Event()
    _cancel_events[req_id] = ev
    mark_turn_active(session_id, req_id)
    if _v2:
        begin_v2_prompt(req_id, session_id, chunks)
    thread = threading.Thread(target=_prompt_thread, args=(req_id, session_id, prompt_text, scenario_name, ev), daemon=True)
    thread.start()


def _prompt_thread(req_id, session_id, prompt_text, scenario_name, ev):
    try:
        run_scenario(req_id, session_id, prompt_text, scenario_name)
    finally:
        _cancel_events.pop(req_id, None)
        clear_turn_active(session_id, req_id)


def handle_steering(req_id, params):
    session_id = params.get("sessionId", "")
    delay = steering_delay_ms()
    if delay:
        time.sleep(delay / 1000.0)
    if not steering_supported():
        error(req_id, -32601, "steering not supported")
        return
    if scenario_flag("steering.force_error"):
        error(req_id, -32000, "mock steering error")
        return
    if scenario_flag("steering.force_prompt_required") or not turn_is_active(session_id):
        reply(req_id, {"outcome": "promptRequired", "reason": "noRunningTurn"})
        return
    if _v2:
        echo_user(session_id, params["prompt"])
    reply(req_id, {"outcome": "injected"})


def handle_request(msg):
    global _v2, _rewind
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        _v2 = params.get("protocolVersion") == 2 and scenario_flag("v2.supported")
        if _v2:
            _rewind = "rewind" in params.get("capabilities", {}).get("session", {})
            return reply(req_id, {
                "protocolVersion": 2,
                "info": {"name": "Mock ACP", "version": "0.2.0"},
                "capabilities": {"session": {"prompt": {"image": {}}, "systemPrompt": {}, **({"fork": {}} if scenario_flag("fork.supported") else {})}},
                "_meta": {"steering": {"supported": steering_supported()}},
                "authMethods": [],
            })
        capabilities = {
            "loadSession": True,
            "promptCapabilities": {"image": True, "audio": False, "embeddedContext": False},
            "sessionCapabilities": {"resume": {}, "list": {}, "close": {}},
        }
        if steering_supported():
            capabilities["_meta"] = {"steering": {"supported": True}}
        if scenario_flag("fork.supported"):
            capabilities["sessionCapabilities"]["fork"] = {}
        reply(
            req_id,
            {
                "protocolVersion": 1,
                "agentCapabilities": capabilities,
                "agentInfo": {"name": "Mock ACP", "title": "Mock ACP Agent", "version": "0.1.0"},
                "authMethods": [],
            },
        )
    elif method == "session/new":
        if fork_delay_ms():
            time.sleep(fork_delay_ms() / 1000.0)
        session_id = "mock-" + uuid.uuid4().hex[:8]
        _sessions[session_id] = {"cwd": params.get("cwd"), "turns": []}
        reply(req_id, {"sessionId": session_id, "configOptions": config_options(), "availableCommands": [{"name": "plan", "description": "Switch to plan mode"}]})
    elif method == "session/fork":
        import copy as _copy

        if fork_delay_ms():
            time.sleep(fork_delay_ms() / 1000.0)
        source_id = params.get("sessionId")
        # Each Coterie session is its own process; like a persisted harness,
        # fall back to the turns saved on disk for an unknown source.
        if source_id not in _sessions and LOG_PATH and os.path.isfile(f"{LOG_PATH}.{source_id}.json"):
            with open(f"{LOG_PATH}.{source_id}.json", encoding="utf-8") as file:
                _sessions[source_id] = {"cwd": params.get("cwd"), "turns": json.load(file)}
        if source_id not in _sessions:
            return error(req_id, -32002, "unknown session")
        session_id = "mock-" + uuid.uuid4().hex[:8]
        _sessions[session_id] = {"cwd": params.get("cwd"), "turns": _copy.deepcopy(_sessions[source_id].get("turns", []))}
        save_turns(session_id)
        reply(req_id, {"sessionId": session_id, "configOptions": config_options(), "availableCommands": [{"name": "plan", "description": "Switch to plan mode"}]})
    elif _v2 and method == "session/rewind":
        sid, cursor = params["sessionId"], params["cursorId"]
        turns = _sessions[sid]["turns"]
        for index, events in enumerate(turns):
            if _rewind and any(event.get("cursorId") == cursor for event in events):
                del turns[index:]
                save_turns(sid)
                send_update(sid, {"sessionUpdate": "session_rewound", "cursorId": cursor})
                return reply(req_id, {})
        error(req_id, -32602, "unknown rewind point")
    elif method == "session/prompt":
        handle_prompt(req_id, params)
    elif method == "_session/steering":
        handle_steering(req_id, params)
    elif method == "session/cancel":
        _log_cancel(params)
        # session/cancel is a notification per ACP, but tolerate it as a request too.
        if req_id is not None:
            reply(req_id, {})
    elif method == "session/set_config_option":
        if _v2 and params.get("type") != "id":
            return error(req_id, -32602, "missing config value type")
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
    elif _v2 and method == "session/resume":
        sid = params["sessionId"]
        if not re.fullmatch(r"mock-[0-9a-f]{8}", sid) or not os.path.isfile(f"{LOG_PATH}.{sid}.json"):
            return error(req_id, -32002, "unknown session")
        with open(f"{LOG_PATH}.{sid}.json", encoding="utf-8") as file:
            turns = json.load(file)
        _sessions[sid] = {"cwd": params["cwd"], "turns": turns}
        if params.get("replayFrom") == {"type": "start"}:
            for turn in turns:
                for event in turn:
                    send_update(sid, event, replay=True)
            send_update(sid, {"sessionUpdate": "replay_complete"})
        reply(req_id, {"configOptions": config_options()})
    elif method in ("session/load", "session/resume"):
        session_id = params.get("sessionId") or ("mock-" + uuid.uuid4().hex[:8])
        fresh = session_id not in _sessions
        _sessions.setdefault(session_id, {"cwd": params.get("cwd"), "turns": []})
        # A fresh process has no in-memory history (e.g. after :restart);
        # real v1 agents replay it during load, so mirror that from the
        # recorded turns file when present.
        if fresh and LOG_PATH:
            turns_path = f"{LOG_PATH}.{session_id}.json"
            if os.path.isfile(turns_path):
                with open(turns_path, encoding="utf-8") as file:
                    for turn in json.load(file):
                        for event in turn:
                            send_update(session_id, event, replay=True)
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
