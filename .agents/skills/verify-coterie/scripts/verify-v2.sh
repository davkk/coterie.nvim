#!/bin/sh
set -eu

driver="$(dirname "$0")/coterie-verify.sh"
COTERIE_VERIFY_ROOT=$(mktemp -d /tmp/coterie-v2.XXXXXXXX)
export COTERIE_VERIFY_ROOT
run="$COTERIE_VERIFY_ROOT/chat"
drive() {
    action=$1
    shift
    "$driver" "$action" chat "$@"
}
finish() {
    drive doctor || true
    drive pane "$run/evidence/final.txt" || true
    drive buf "$run/evidence/final.json" || true
    drive cleanup
}
submit() {
    drive send G
    drive wait 'vim.bo.modifiable and vim.fn.line(".")==vim.fn.line("$")'
    drive send i
    drive type "$1"
    drive send Escape ':w' Enter
}
drive launch
trap finish EXIT
drive doctor
touch "$run/scenarios/v2.supported"
printf '%s\n' '[{"sleep_ms":1500},{"update":{"sessionUpdate":"agent_message_chunk","messageId":"answer","content":{"type":"text","text":"first done"}}}]' > "$run/scenarios/slow.json"
drive rpc 'return (function() local cmd=vim.g.coterie.mock; vim.g.coterie={mock=cmd, modern={cmd=cmd, protocol_version=2}} end)()'
drive send ':Coterie modern' Enter
drive wait 'require("acp").info().status=="ready" and require("acp").info().protocol_version==2'
drive send ':Coterie model mock-large' Enter
drive wait 'require("acp").info().model=="mock-large"'
submit 'first [[mock:slow]]'
drive wait 'require("acp").info().busy'
submit 'second'
drive wait 'require("acp").info().queue==1'
drive wait 'not require("acp").info().busy and require("acp").info().turn_seq==2'
drive wait 'vim.fn.search("^Mock reply: second$", "nw")>0'
drive send 'gg/^second$' Enter
drive wait 'vim.bo.modifiable and vim.fn.getline(".")=="second"'
drive send cc
drive type 'revised'
drive send Escape ':w' Enter
drive wait 'not require("acp").info().busy and require("acp").info().turn_seq==3'
drive wait 'vim.fn.search("^Mock reply: revised$", "nw")>0'
drive buf "$run/evidence/edited.json"
sid=$(drive rpc 'require("acp").info().session_id')
drive send ':bwipeout!' Enter
drive send ":Coterie modern $sid" Enter
drive wait 'require("acp").info().status=="ready" and vim.fn.search("^Mock reply: revised$", "nw")>0'
drive send 'gg/^revised$' Enter
drive wait 'vim.bo.modifiable and vim.fn.getline(".")=="revised"'
drive send G
drive wait 'vim.bo.modifiable and vim.fn.line(".")==vim.fn.line("$")'
drive rpc 'require("acp").attach_image_data("image/png",vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))'
drive wait 'vim.bo.modifiable and vim.fn.line(".") < vim.fn.line("$")'
drive send i
drive type 'image'
drive send Escape ':w' Enter
drive wait 'not require("acp").info().busy and vim.fn.search("^Mock reply: image$", "nw")>0'
submit 'cancel [[mock:slow]]'
drive wait 'require("acp").info().busy'
drive send C-c
drive wait 'not require("acp").info().busy'
drive send ':Coterie new mock' Enter
drive wait 'require("acp").info().status=="ready" and require("acp").info().protocol_version==1'
submit 'legacy'
# The first prompt of a session carries the guide pointer when the harness
# has no systemPrompt/env guide delivery, so the mock echo ends with the
# prompt text instead of equaling it.
drive wait 'not require("acp").info().busy and (require("acp").last_reply() or ""):match("legacy$") ~= nil'
drive doctor
python3 - "$run" <<'PY'
import json
import pathlib
import sys
run = pathlib.Path(sys.argv[1])
lines = json.loads((run / "evidence/edited.json").read_text())
assert lines.count("first [[mock:slow]]") == lines.count("revised") == 1, lines
assert "first done" in lines and "Mock reply: revised" in lines and "second" not in str(lines), lines
requests = [m["msg"] for m in map(json.loads, (run / "agent.log").read_text().splitlines()) if m["dir"] == "in"]
assert [r["params"]["protocolVersion"] for r in requests if r.get("method") == "initialize"] == [2, 2, 1]
prompts = [r["params"]["prompt"] for r in requests if r.get("method") == "session/prompt"]
assert [block["type"] for block in prompts[3]] == ["text", "image"], prompts[3]
assert [r["method"] for r in requests if r.get("method") in ("session/prompt", "session/rewind", "session/resume", "session/cancel")] == [
    "session/prompt", "session/prompt", "session/rewind", "session/prompt",
    "session/resume", "session/prompt", "session/prompt", "session/cancel", "session/prompt"
]
PY
