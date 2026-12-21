#!/usr/bin/env bash
# Manage the OpenWhispr ASR shim on macOS.
#
# start/stop control the running service and are independent of auto-start.
# enable/disable only control auto-start on login (launchd).
#
# Usage: ./service.sh enable|disable|start|stop|status

set -euo pipefail

LABEL="com.aui.paraformer-shim"
SERVICE_NAME="paraformer_chuan_shim.py"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN="gui/$(id -u)"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs"
OUT_LOG="$LOG_DIR/paraformer-shim.log"
ERR_LOG="$LOG_DIR/paraformer-shim.err.log"
PID_FILE="$LOG_DIR/paraformer-shim.pid"

usage() {
    cat <<EOF
Usage: ./service.sh <command>

Commands:
  start    Start the shim now (does not change auto-start)
  stop     Stop the shim now (does not change auto-start)
  enable   Enable auto-start on login (does not start the shim now)
  disable  Disable auto-start on login (does not stop the shim now)
  status   Show auto-start and service status
EOF
}

fail() {
    echo "Error: $*" >&2
    exit 1
}

is_loaded() {
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1
}

launchd_pid() {
    local info

    is_loaded || return 0
    info="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null || true)"
    printf '%s\n' "$info" | sed -n 's/^[[:space:]]*pid = //p' | head -1
}

pid_file_pid() {
    local pid command

    [ -f "$PID_FILE" ] || return 0
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    case "$pid" in
        ''|*[!0-9]*) rm -f "$PID_FILE"; return 0 ;;
    esac
    if kill -0 "$pid" 2>/dev/null; then
        command="$(ps -p "$pid" -o command= 2>/dev/null || true)"
        case "$command" in
            *"$SERVICE_NAME"*) echo "$pid"; return 0 ;;
        esac
    fi
    rm -f "$PID_FILE"
}

running_pid() {
    local pid

    pid="$(launchd_pid)"
    if [ -n "$pid" ]; then
        echo "$pid"
        return 0
    fi
    pid_file_pid
}

find_python() {
    local candidates=()
    local python

    if [ -n "${SHIM_PYTHON:-}" ]; then
        [ -x "$SHIM_PYTHON" ] || fail "SHIM_PYTHON is not executable: $SHIM_PYTHON"
        candidates+=("$SHIM_PYTHON")
    else
        [ -x "$PROJECT_DIR/.venv/bin/python" ] && candidates+=("$PROJECT_DIR/.venv/bin/python")
        if command -v python3 >/dev/null 2>&1; then
            candidates+=("$(command -v python3)")
        fi
        [ -x /usr/local/bin/python3 ] && candidates+=("/usr/local/bin/python3")
        [ -x /usr/bin/python3 ] && candidates+=("/usr/bin/python3")
    fi

    for python in "${candidates[@]}"; do
        if "$python" -c "import sherpa_onnx" >/dev/null 2>&1; then
            echo "$python"
            return 0
        fi
    done

    fail "No Python interpreter with sherpa_onnx found. Install it or set SHIM_PYTHON=/path/to/python"
}

write_plist() {
    local python="$1"

    mkdir -p "$PLIST_DIR" "$LOG_DIR"

    "$python" - "$PLIST_PATH" "$LABEL" "$python" "$PROJECT_DIR/$SERVICE_NAME" \
        "$PROJECT_DIR" "$OUT_LOG" "$ERR_LOG" <<'PY'
import plistlib
import sys

plist_path, label, python, script, workdir, out_log, err_log = sys.argv[1:8]

data = {
    "Label": label,
    "ProgramArguments": [python, script],
    "WorkingDirectory": workdir,
    "RunAtLoad": True,
    "EnvironmentVariables": {
        "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "PYTHONUNBUFFERED": "1",
    },
    "StandardOutPath": out_log,
    "StandardErrorPath": err_log,
}

with open(plist_path, "wb") as f:
    plistlib.dump(data, f)
PY
}

legacy_plists() {
    local plist
    for plist in "$PLIST_DIR"/*.plist; do
        [ -f "$plist" ] || continue
        [ "$plist" = "$PLIST_PATH" ] && continue
        if grep -q "$SERVICE_NAME" "$plist" 2>/dev/null; then
            echo "$plist"
        fi
    done
}

remove_legacy_plists() {
    local plist label

    while IFS= read -r plist; do
        [ -n "$plist" ] || continue
        label="$(/usr/libexec/PlistBuddy -c "Print :Label" "$plist" 2>/dev/null || true)"
        if [ -n "$label" ]; then
            launchctl bootout "$DOMAIN/$label" >/dev/null 2>&1 || true
        fi
        rm -f "$plist"
        echo "Removed old launch agent${label:+: $label}"
    done < <(legacy_plists)
}

cmd_start() {
    local python pid

    pid="$(running_pid)"
    if [ -n "$pid" ]; then
        echo "Shim is already running (pid $pid)."
        return 0
    fi

    python="$(find_python)"
    mkdir -p "$LOG_DIR"
    cd "$PROJECT_DIR"
    PYTHONUNBUFFERED=1 nohup "$python" -u "$PROJECT_DIR/$SERVICE_NAME" \
        >>"$OUT_LOG" 2>>"$ERR_LOG" </dev/null &
    pid=$!
    echo "$pid" > "$PID_FILE"
    sleep 1

    if ! kill -0 "$pid" 2>/dev/null; then
        rm -f "$PID_FILE"
        fail "Shim exited right after start. Check $ERR_LOG"
    fi
    echo "Shim started (pid $pid)."
}

cmd_stop() {
    local pid stopped=0

    if is_loaded; then
        launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
        stopped=1
    fi

    pid="$(pid_file_pid)"
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        local i
        for i in $(seq 1 20); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.25
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
        stopped=1
    fi

    if [ "$stopped" -eq 1 ]; then
        echo "Shim stopped."
    else
        echo "Shim is not running."
    fi
}

cmd_enable() {
    local python

    python="$(find_python)"
    remove_legacy_plists
    write_plist "$python"
    echo "Auto-start enabled (launch agent: $LABEL)."
    if [ -z "$(running_pid)" ]; then
        echo "It will start on next login. To start now: ./service.sh start"
    fi
}

cmd_disable() {
    rm -f "$PLIST_PATH"
    remove_legacy_plists
    echo "Auto-start disabled. Running shim (if any) was left untouched."
}

cmd_status() {
    local pid

    if [ -f "$PLIST_PATH" ]; then
        echo "Auto-start: enabled ($PLIST_PATH)"
    else
        echo "Auto-start: disabled"
    fi

    local legacy
    legacy="$(legacy_plists || true)"
    if [ -n "$legacy" ]; then
        echo "Old auto-start entry found:"
        echo "$legacy"
        echo "Run ./service.sh enable to replace it."
    fi

    pid="$(launchd_pid)"
    if [ -n "$pid" ]; then
        echo "Service: running (pid $pid, launchd)"
    else
        pid="$(pid_file_pid)"
        if [ -n "$pid" ]; then
            echo "Service: running (pid $pid, manual)"
        else
            echo "Service: not running"
        fi
    fi

    echo "Logs: $OUT_LOG"
    echo "      $ERR_LOG"
}

if [ $# -lt 1 ]; then
    usage
    exit 1
fi

case "$1" in
    enable)  cmd_enable ;;
    disable) cmd_disable ;;
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    status)  cmd_status ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 1 ;;
esac
