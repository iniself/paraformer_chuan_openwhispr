#!/usr/bin/env bash
# Manage the OpenWhispr ASR shim as a macOS launchd agent.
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

usage() {
    cat <<EOF
Usage: ./service.sh <command>

Commands:
  enable   Enable auto-start on login and start the shim now
  disable  Stop the shim and remove auto-start on login
  start    Start the shim now (requires enable)
  stop     Stop the shim now (keeps auto-start)
  status   Show auto-start and process status
EOF
}

fail() {
    echo "Error: $*" >&2
    exit 1
}

is_loaded() {
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1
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

cmd_enable() {
    local python

    python="$(find_python)"
    remove_legacy_plists
    if is_loaded; then
        launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
    fi
    write_plist "$python"
    launchctl enable "$DOMAIN/$LABEL"
    launchctl bootstrap "$DOMAIN" "$PLIST_PATH"
    echo "Auto-start enabled and shim started with: $python"
}

cmd_disable() {
    if is_loaded; then
        launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
    fi
    rm -f "$PLIST_PATH"
    remove_legacy_plists
    echo "Auto-start disabled and shim stopped."
}

cmd_start() {
    [ -f "$PLIST_PATH" ] || fail "Auto-start is not enabled. Run: ./service.sh enable"
    if is_loaded; then
        echo "Shim is already loaded."
        return 0
    fi
    launchctl enable "$DOMAIN/$LABEL"
    launchctl bootstrap "$DOMAIN" "$PLIST_PATH"
    echo "Shim started."
}

cmd_stop() {
    if ! is_loaded; then
        echo "Shim is not running."
        return 0
    fi
    launchctl bootout "$DOMAIN/$LABEL"
    echo "Shim stopped."
}

cmd_status() {
    local info state pid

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
        echo "Run ./service.sh enable to migrate it."
    fi

    if is_loaded; then
        info="$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null || true)"
        state="$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*state = //p' | head -1)"
        pid="$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*pid = //p' | head -1)"
        echo "Launchd: loaded (state=${state:-unknown}${pid:+, pid=$pid})"
    else
        echo "Launchd: not loaded"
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
