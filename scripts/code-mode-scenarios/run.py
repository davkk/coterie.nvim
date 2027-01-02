#!/usr/bin/env python3
"""Drive real agents through rerunnable Coterie Code Mode scenarios."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
VERIFY = REPO / ".agents/skills/verify-coterie/scripts/coterie-verify.sh"
SCENARIOS = HERE / "scenarios"
EXPECTED_TOOLS = [
    "guide",
    "list_agents",
    "list_harnesses",
    "launch_agent",
    "set_agent_model",
    "send_agent",
    "ask_agent",
    "wait_agent",
    "read_agent",
    "settle_agent",
    "stop_agent",
]
ALL_SCENARIOS = ["guide-discovery", "collaboration"]


class ScenarioError(RuntimeError):
    pass


def lua_str(value: str) -> str:
    eq = ""
    while True:
        close = f"]{eq}]"
        if close not in value and not value.endswith(f"]{eq}"):
            return f"[{eq}[{value}{close}"
        eq += "="


def norm(text: str) -> str:
    return re.sub(r"\s+", " ", text).strip()


class CoterieHost:
    def __init__(self, name: str, root: Path, harness: str, cmd: list[str], model: str, effort: str, timeout: int):
        self.name = name
        self.root = root
        self.run_dir = root / name
        self.harness = harness
        self.cmd = cmd
        self.model = model
        self.effort = effort
        self.timeout = timeout
        self.env = os.environ.copy()
        self.env["COTERIE_VERIFY_ROOT"] = str(root)
        self.env["SCENARIO_OPENCODE_DATA_HOME"] = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local/share")
        self.keep = os.environ.get("SCENARIO_KEEP") == "1"

    def verify(self, *args: str, timeout: int | None = None) -> str:
        argv = [str(VERIFY), *map(str, args)]
        try:
            result = subprocess.run(
                argv,
                cwd=REPO,
                env=self.env,
                text=True,
                capture_output=True,
                timeout=timeout or (self.timeout + 30),
            )
        except subprocess.TimeoutExpired as exc:
            raise ScenarioError(f"command timed out: {' '.join(argv)}: {exc}") from exc
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            raise ScenarioError(f"command failed ({result.returncode}): {' '.join(argv)}\n{detail}")
        return result.stdout.strip()

    def rpc(self, expr: str, timeout: int | None = None) -> str:
        return self.verify("rpc", self.name, expr, timeout=timeout)

    def rpc_json(self, expr: str, timeout: int | None = None):
        out = self.rpc(expr, timeout=timeout)
        try:
            return json.loads(out)
        except json.JSONDecodeError as exc:
            raise ScenarioError(f"invalid JSON from RPC: {out!r}") from exc

    def launch(self) -> None:
        self.verify("launch", self.name, timeout=30)
        self.verify("doctor", self.name, timeout=30)
        expr = f"""return (function()
            local harness = {lua_str(self.harness)}
            local cmd = vim.json.decode({lua_str(json.dumps(self.cmd))})
            local cfg = {{ [harness] = {{ cmd = cmd }} }}
            if harness == "opencode" and vim.env.SCENARIO_OPENCODE_DATA_HOME and vim.env.SCENARIO_OPENCODE_DATA_HOME ~= "" then
                cfg[harness].env = {{ XDG_DATA_HOME = vim.env.SCENARIO_OPENCODE_DATA_HOME }}
            end
            vim.g.coterie = cfg
            return vim.json.encode({{ ok = true }})
        end)()"""
        self.rpc_json(expr)

    @staticmethod
    def _session_expr(name: str) -> str:
        return f"""(function()
            for _, session in ipairs(require("acp").all_sessions()) do
                local info = session.info()
                if info.name == {lua_str(name)} then return info end
            end
            return nil
        end)()"""

    def session_info(self, name: str):
        expr = f"""return (function()
            local info = {self._session_expr(name)}
            if not info then return vim.json.encode({{ exists = false }}) end
            return vim.json.encode({{ exists = true, info = info }})
        end)()"""
        return self.rpc_json(expr)

    def launch_worker(self, name: str, cwd: Path, prompt: str) -> str:
        args = {
            "name": name,
            "harness": self.harness,
            "prompt": prompt,
            "cwd": str(cwd),
        }
        if self.model:
            args["model"] = self.model
        if self.effort:
            args["effort"] = self.effort
        expr = f"""return (function()
            local args = vim.json.decode({lua_str(json.dumps(args))})
            local result = require("acp").agent_tool("launch_agent", args, {{}})
            return vim.json.encode(result or {{}})
        end)()"""
        result = self.rpc_json(expr)
        if result.get("isError"):
            raise ScenarioError(f"launch_agent failed: {result.get('text')}")
        return result.get("text", "")

    def wait_worker(self, name: str, timeout: int | None = None) -> dict:
        timeout = timeout or self.timeout
        deadline = time.monotonic() + timeout
        last = None
        while True:
            found = self.session_info(name)
            if found.get("exists"):
                info = found["info"]
                last = info
                if info.get("status") == "error" or info.get("failed"):
                    raise ScenarioError(f"worker {name} failed: {json.dumps(info, indent=2)}")
                if info.get("requires_action"):
                    raise ScenarioError(f"worker {name} is waiting for action: {json.dumps(info, indent=2)}")
                if (
                    info.get("status") == "ready"
                    and not info.get("busy")
                    and not info.get("working")
                    and (info.get("queue") or 0) == 0
                    and (info.get("turn_seq") or 0) >= 1
                ):
                    return info
            if time.monotonic() >= deadline:
                raise ScenarioError(
                    f"timed out waiting for worker {name} after {timeout}s; last info: {json.dumps(last)}"
                )
            time.sleep(1)

    def read_agent(self, name: str, all: bool = False) -> str:
        expr = f"""return (function()
            local result = require("acp").agent_tool("read_agent", {{
                name = {lua_str(name)},
                all = {"true" if all else "false"},
            }}, {{}})
            return vim.json.encode(result or {{}})
        end)()"""
        result = self.rpc_json(expr)
        if result.get("isError"):
            raise ScenarioError(f"read_agent({name}) failed: {result.get('text')}")
        return result.get("text", "")

    def cleanup(self) -> None:
        if self.keep:
            print(f"kept instance: {self.name} (sockets under {self.run_dir})")
            return
        try:
            self.rpc_json(
                'return (function() require("acp").shutdown_agents(); return vim.json.encode({ ok = true }) end)()',
                timeout=15,
            )
        except Exception:
            pass
        try:
            self.verify("cleanup", self.name, timeout=30)
        except Exception as exc:
            print(f"warning: cleanup failed for {self.name}: {exc}", file=sys.stderr)


def save_evidence(host: CoterieHost, name: str, payload: dict) -> None:
    evidence = host.run_dir / "evidence"
    evidence.mkdir(parents=True, exist_ok=True)
    for filename, content in payload.items():
        path = evidence / filename
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, (dict, list)):
            path.write_text(json.dumps(content, indent=2, ensure_ascii=False) + "\n")
        else:
            path.write_text(str(content))


def guide_sentence() -> str:
    guide = (REPO / "skills/coterie/SKILL.md").read_text()
    for line in guide.splitlines():
        text = line.strip()
        if text.startswith("Finding the right problem"):
            return text
    raise ScenarioError("problem-finding sentence not found in skills/coterie/SKILL.md")


def scenario_guide(host: CoterieHost) -> dict:
    workspace = host.run_dir / "evidence/workspace"
    workspace.mkdir(parents=True, exist_ok=True)

    prompt = (SCENARIOS / "guide-discovery/prompt.md").read_text()
    worker = "guide-test"
    uri = host.launch_worker(worker, workspace, prompt)
    info = host.wait_worker(worker)
    reply = host.read_agent(worker, all=False)
    transcript = host.read_agent(worker, all=True)

    expected_path = str((REPO / "skills/coterie/SKILL.md").resolve())
    expected_sentence = guide_sentence()
    checks = {
        "guide path": expected_path in reply,
        "tool names": all(
            re.search(rf"(?<![A-Za-z0-9_]){re.escape(tool)}(?![A-Za-z0-9_])", reply)
            for tool in EXPECTED_TOOLS
        ),
        "harness": re.search(rf"(?<![A-Za-z0-9_]){re.escape(host.harness)}(?![A-Za-z0-9_])", reply, re.I)
        is not None,
        "problem sentence": norm(expected_sentence).lower() in norm(reply).lower(),
        "session marker": re.search(rf"(?<![A-Za-z0-9_]){re.escape(worker)}(?![A-Za-z0-9_])", reply)
        is not None
        and re.search(r"\(\s*you\s*\)", reply, re.I) is not None,
    }
    save_evidence(
        host,
        "guide-discovery",
        {
            "worker-uri.txt": uri + "\n",
            "reply.txt": reply,
            "transcript-all.txt": transcript,
            "info.json": info,
            "checks.json": checks,
            "expected.json": {
                "guide_path": expected_path,
                "tools": EXPECTED_TOOLS,
                "harness": host.harness,
                "sentence": expected_sentence,
                "session_marker": "(you)",
            },
        },
    )
    failed = [name for name, ok in checks.items() if not ok]
    if failed:
        raise ScenarioError(f"guide-discovery checks failed: {', '.join(failed)}\nreply:\n{reply}")
    return {"passed": True, "checks": checks, "worker": worker, "uri": uri}

def scenario_collaboration(host: CoterieHost) -> dict:
    workspace = host.run_dir / "evidence/workspace"
    shutil.copytree(SCENARIOS / "collaboration/workspace", workspace)

    scout_prompt = (SCENARIOS / "collaboration/scout.md").read_text()
    scout_uri = host.launch_worker("scout", workspace, scout_prompt)

    lead_prompt = (SCENARIOS / "collaboration/lead.md").read_text()
    lead_uri = host.launch_worker("lead", workspace, lead_prompt)
    lead_info = host.wait_worker("lead")
    scout_after = host.wait_worker("scout")

    lead_reply = host.read_agent("lead", all=False)
    lead_transcript = host.read_agent("lead", all=True)
    scout_reply = host.read_agent("scout", all=False)
    scout_transcript = host.read_agent("scout", all=True)
    answer_path = workspace / "answer.txt"
    answer = answer_path.read_text().strip() if answer_path.exists() else None

    checks = {
        "answer.txt": answer == "42",
        "lead reply": "42" in lead_reply,
        "scout messaged": "[from lead]" in scout_transcript and "17" in scout_reply,
    }
    save_evidence(
        host,
        "collaboration",
        {
            "lead-uri.txt": lead_uri + "\n",
            "scout-uri.txt": scout_uri + "\n",
            "lead-reply.txt": lead_reply,
            "lead-transcript-all.txt": lead_transcript,
            "lead-info.json": lead_info,
            "scout-reply.txt": scout_reply,
            "scout-transcript-all.txt": scout_transcript,
            "scout-after.json": scout_after,
            "answer.txt": (answer or "") + "\n",
            "checks.json": checks,
        },
    )
    failed = [name for name, ok in checks.items() if not ok]
    if failed:
        raise ScenarioError(f"collaboration checks failed: {', '.join(failed)}\nlead reply:\n{lead_reply}")
    return {
        "passed": True,
        "checks": checks,
        "lead_uri": lead_uri,
        "scout_uri": scout_uri,
        "answer": answer,
    }

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scenarios", nargs="*", choices=ALL_SCENARIOS, metavar="scenario", help="scenarios to run")
    parser.add_argument("--root", default=os.environ.get("SCENARIO_ROOT", "/tmp/opencode/coterie-scenarios"))
    args = parser.parse_args()
    scenarios = args.scenarios or ALL_SCENARIOS

    harness = os.environ.get("SCENARIO_HARNESS", "opencode")
    cmd = os.environ.get("SCENARIO_CMD", "opencode acp").split()
    model = os.environ.get("SCENARIO_MODEL", "opencode-go/deepseek-v4.1-flash")
    effort = os.environ.get("SCENARIO_EFFORT", "low")
    timeout = int(os.environ.get("SCENARIO_TIMEOUT", "120"))

    base = Path(args.root).expanduser().resolve()
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    run_root = base / f"{stamp}-{os.getpid()}"
    run_root.mkdir(parents=True, exist_ok=False)
    print(f"evidence root: {run_root}")

    results = {}
    for name in scenarios:
        host = CoterieHost(name, run_root, harness, cmd, model, effort, timeout)
        print(f"[{name}] starting...", flush=True)
        started = time.time()
        try:
            host.launch()
            result = scenario_guide(host) if name == "guide-discovery" else scenario_collaboration(host)
            results[name] = {"passed": True, **result}
            print(f"[{name}] PASS ({time.time() - started:.1f}s)", flush=True)
        except Exception as exc:
            results[name] = {"passed": False, "error": str(exc)}
            print(f"[{name}] FAIL: {exc}", file=sys.stderr, flush=True)
            try:
                save_evidence(host, name, {"error.txt": str(exc) + "\n"})
            except Exception:
                pass
            if host.run_dir.exists():
                try:
                    pane = host.verify("pane", host.name, timeout=10)
                    save_evidence(host, name, {"pane.txt": pane + "\n"})
                except Exception:
                    pass
        finally:
            host.cleanup()

    summary = {"root": str(run_root), "results": results}
    (run_root / "results.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps(summary, indent=2, ensure_ascii=False))
    return 0 if all(item.get("passed") for item in results.values()) else 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ScenarioError as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1)
