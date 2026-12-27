#!/usr/bin/env bash
# Isolated PTY harness for coterie.nvim verification.
# Run from the repo root. Each instance gets its own tmux session name, XDG dirs,
# Unix socket, agent log, and evidence dir under $COTERIE_VERIFY_ROOT.
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="${COTERIE_REPO:-$(cd "$SKILL_DIR/../../.." && pwd)}"
ROOT="${COTERIE_VERIFY_ROOT:-/tmp/coterie-verify}"
TMUX_SOCKET="${COTERIE_TMUX_SOCKET:-coterie-verify}"
MOCK="$SKILL_DIR/scripts/mock_acp_agent.py"

run_dir() { echo "$ROOT/$1"; }

tmux_cmd() { tmux -L "$TMUX_SOCKET" "$@"; }

cmd_launch() {
    local name="${1:?usage: coterie-verify.sh launch <name>}"
    local run
    run="$(run_dir "$name")"
    if tmux_cmd has-session -t "$name" 2>/dev/null; then
        echo "session $name already running ($run)" >&2
        exit 1
    fi
    mkdir -p "$run/state" "$run/data" "$run/cache" "$run/scenarios" "$run/evidence"
    printf '%s\n' "$REPO" > "$run/repo"
    local cmd
    cmd="env XDG_STATE_HOME='$run/state' XDG_DATA_HOME='$run/data' XDG_CACHE_HOME='$run/cache' \
MOCK_ACP_LOG='$run/agent.log' \
MOCK_ACP_SCENARIO_DIR='$run/scenarios' \
MOCK_ACP_PIDFILE='$run/agent.pid' \
nvim --clean --listen '$run/nvim.sock' \
--cmd 'set rtp^=$REPO' \
--cmd 'lua vim.g.coterie = { mock = { \"python3\", \"$MOCK\" } }'"
    tmux_cmd new-session -d -s "$name" -x 140 -y 45 -c "$REPO" "$cmd"
    for _ in $(seq 1 100); do
        if [ -S "$run/nvim.sock" ]; then
            local ready=""
            ready="$(cmd_rpc "$name" 'return vim.v.vim_did_enter == 1 and vim.fn.exists(":Coterie") == 2' 2>/dev/null || true)"
            if [ "$ready" = true ]; then
                echo "$run"
                return 0
            fi
        fi
        sleep 0.1
    done
    echo "launch failed: nvim socket $run/nvim.sock never answered" >&2
    tmux_cmd capture-pane -p -t "$name" >&2 || true
    exit 1
}

cmd_doctor() {
    local name="${1:?usage: coterie-verify.sh doctor <name>}"
    local run
    run="$(run_dir "$name")"
    local fail=0
    check() {
        local label="$1"
        shift
        if "$@" >/dev/null; then echo "ok: $label"; else echo "FAIL: $label" >&2; fail=1; fi
    }
    check "tmux session $name exists" tmux_cmd has-session -t "$name"
    check "nvim socket answers" test -S "$run/nvim.sock"
    check "nvim rpc works" nvim --server "$run/nvim.sock" --remote-expr 1
    local exists="" loaded="" err=""
    exists="$(cmd_rpc "$name" 'vim.fn.exists(":Coterie")' || true)"
    loaded="$(cmd_rpc "$name" 'pcall(require, "acp") and "yes" or "no"' || true)"
    err="$(cmd_rpc "$name" 'vim.v.errmsg' || true)"
    check "plugin/acp.lua sourced and :Coterie exists (got '$exists')" test "$exists" = 2
    check "acp module loads (got '$loaded')" test "$loaded" = yes
    check "mock agent script executable" test -x "$MOCK"
    check "no vim errors (got '$err')" test -z "$err"
    return "$fail"
}

base64_lua() { printf '%s' "$1" | base64 -w0; }

cmd_rpc() {
    local name="${1:?usage: coterie-verify.sh rpc <name> <lua-expr>}"
    local expr="${2:?usage}"
    case "$expr" in
        return\ *|return[[:space:]]*) ;;
        *) expr="return $expr" ;;
    esac
    local run
    run="$(run_dir "$name")"
    local b64
    b64="$(base64_lua "$expr")"
    nvim --server "$run/nvim.sock" --remote-expr "luaeval(\"loadstring(vim.base64.decode('$b64'))()\")" 2>/dev/null
}

cmd_send() {
    local name="${1:?usage: coterie-verify.sh send <name> <keys...>}"
    shift
    tmux_cmd send-keys -t "$name" "$@"
}

cmd_type() {
    local name="${1:?usage: coterie-verify.sh type <name> <literal text>}"
    local text="${2-}"
    tmux_cmd send-keys -t "$name" -l -- "$text"
}

cmd_pane() {
    local name="${1:?usage: coterie-verify.sh pane <name> [evidence-file]}"
    local out="${2-}"
    local capture
    capture="$(tmux_cmd capture-pane -p -J -t "$name")"
    if [ -n "$out" ]; then
        printf '%s\n' "$capture" > "$out"
    else
        printf '%s\n' "$capture"
    fi
}

cmd_buf() {
    local name="${1:?usage: coterie-verify.sh buf <name> [evidence-file]}"
    local out="${2-}"
    local json
    json="$(cmd_rpc "$name" 'vim.json.encode(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false))')"
    if [ -n "$out" ]; then
        printf '%s\n' "$json" > "$out"
    else
        printf '%s\n' "$json"
    fi
}

cmd_wait() {
    local name="${1:?usage: coterie-verify.sh wait <name> <lua-expr> [timeout-seconds]}"
    local expr="${2:?usage}"
    local timeout="${3:-10}"
    local deadline
    deadline=$(( $(date +%s) + timeout ))
    while :; do
        local got
        got="$(cmd_rpc "$name" "tostring(($expr))" || true)"
        if [ "$got" = true ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "timeout waiting for: $expr (last: $got)" >&2
            return 1
        fi
        sleep 0.1
    done
}

cmd_cleanup() {
    local name="${1:?usage: coterie-verify.sh cleanup <name>}"
    local run
    run="$(run_dir "$name")"
    tmux_cmd kill-session -t "$name" 2>/dev/null || true
    if [ -f "$run/agent.pid" ]; then
        local pid
        pid="$(cat "$run/agent.pid" 2>/dev/null || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
        fi
    fi
    rm -rf "$run/state" "$run/data" "$run/cache" "$run/nvim.sock" "$run/nvim.sock.*" "$run/agent.pid"
    # Evidence survives cleanup: $run/evidence and $run/agent.log stay for inspection.
    if ! tmux_cmd list-sessions >/dev/null 2>&1; then
        tmux_cmd kill-server 2>/dev/null || true
    fi
}

cmd_stop_all() {
    tmux -L "$TMUX_SOCKET" kill-server 2>/dev/null || true
}

case "${1-}" in
    launch) shift; cmd_launch "$@" ;;
    doctor) shift; cmd_doctor "$@" ;;
    rpc) shift; cmd_rpc "$@" ;;
    send) shift; cmd_send "$@" ;;
    type) shift; cmd_type "$@" ;;
    pane) shift; cmd_pane "$@" ;;
    buf) shift; cmd_buf "$@" ;;
    wait) shift; cmd_wait "$@" ;;
    cleanup) shift; cmd_cleanup "$@" ;;
    stop-all) shift; cmd_stop_all "$@" ;;
    *) echo "usage: $0 {launch|doctor|rpc|send|type|pane|buf|wait|cleanup|stop-all} ..." >&2; exit 2 ;;
esac
