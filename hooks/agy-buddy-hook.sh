#!/usr/bin/env bash
# agy-buddy-hook.sh — Antigravity CLI (agy) lifecycle hook script for Claude Code Buddy
#
# Reads camelCase hook payload from stdin JSON (provided by agy CLI),
# translates it to the Buddy Unix socket protocol (/tmp/claude-buddy.sock),
# and always outputs `{}` to stdout (strict protojson contract).
#
# Subagent conversations are dropped (C-AGY-ROOT-ONLY): agy fires hooks for
# root and child conversations alike, and one root fan-out can spawn several
# children per second. Each child would otherwise become its own cat and its
# `Stop` would play the task_complete sound — parity with the Claude plugin,
# which hooks `Stop` but not `SubagentStop`. A payload is a child when
# `rootConversationId` is present and differs from `conversationId`; a missing
# field (older agy) keeps the previous behaviour and is treated as root.

SOCKET_PATH="${BUDDY_SOCKET_PATH:-/tmp/claude-buddy.sock}"

# Always satisfy agy's strict protojson stdout contract even if buddy is not running
if [ ! -S "$SOCKET_PATH" ]; then
    printf '{}'
    exit 0
fi

HOOK_INPUT="$(cat)"

# Extract conversationId and cwd once in Python (also find agy ancestor PID,
# and whether this is a child conversation).
# IS_CHILD 必须放第一位：IFS=制表符会把连续空字段折叠成一个分隔符，
# 放末尾时 agy_pid 为空会让标志错位进 AGY_PID。
IFS=$'\t' read -r IS_CHILD SESSION_ID HOOK_EVENT_NAME HOOK_CWD AGY_PID <<EOF
$(HOOK_INPUT="$HOOK_INPUT" python3 - <<'PYMETA'
import os, sys, json, subprocess

try:
    d = json.loads(os.environ.get("HOOK_INPUT", "{}"))
except Exception:
    d = {}

sid = d.get("conversationId") or d.get("session_id") or ""
evt = d.get("hookEventName") or d.get("hook_event_name") or ""
root = d.get("rootConversationId") or ""
cwd = d.get("cwd") or ""
if not cwd:
    ws = d.get("workspacePaths")
    if isinstance(ws, list) and ws:
        cwd = str(ws[0])

# Walk up ancestor processes to locate the agy process PID
agy_pid = ""
pid = os.getppid()
for _ in range(6):
    if pid <= 1:
        break
    try:
        out = subprocess.check_output(
            ["ps", "-o", "ppid=,comm=", "-p", str(pid)],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        parts = out.split(None, 1)
        if len(parts) == 2:
            ppid_s, comm = parts
            base = os.path.basename(comm)
            if base in ("agy", "agy.bin") or "antigravity" in base.lower():
                agy_pid = str(pid)
                break
            pid = int(ppid_s)
        else:
            break
    except Exception:
        break

# Sanitize whitespace for bash read
def clean(v):
    return str(v).replace("\t", " ").replace("\n", " ")

# C-AGY-ROOT-ONLY: child conversation ⇔ rootConversationId present and ≠ conversationId
is_child = "1" if (sid and root and root != sid) else "0"

print(f"{is_child}\t{clean(sid)}\t{clean(evt)}\t{clean(cwd)}\t{clean(agy_pid)}")
PYMETA
)
EOF

# C-AGY-ROOT-ONLY: subagent conversations never reach buddy — no cat, no sound,
# no notification, and no terminal_id lookup (skips the osascript calls below).
if [ "$IS_CHILD" = "1" ]; then
    printf '{}'
    exit 0
fi

# Note: read with default IFS splits on spaces in cwd; re-extract cleanly in final python block,
# and only use python for terminal_id cache key below.
TERMINAL_CACHE_DIR="${BUDDY_TERMINAL_CACHE_DIR:-/tmp/claude-buddy-terminals}"
find "$TERMINAL_CACHE_DIR" -type f -mmin +1440 -delete 2>/dev/null || true
TERMINAL_ID=""

if [ -n "$SESSION_ID" ]; then
    TERMINAL_CACHE="$TERMINAL_CACHE_DIR/agy-$SESSION_ID"
    if [ -f "$TERMINAL_CACHE" ]; then
        TERMINAL_ID="$(cat "$TERMINAL_CACHE")"
    else
        if [ -z "${_BUDDY_TIMEOUT+x}" ]; then
            if command -v timeout >/dev/null 2>&1; then
                _BUDDY_TIMEOUT="timeout 0.5"
            elif command -v gtimeout >/dev/null 2>&1; then
                _BUDDY_TIMEOUT="gtimeout 0.5"
            else
                _BUDDY_TIMEOUT=""
            fi
            export _BUDDY_TIMEOUT
        fi
        if [ -n "$HOOK_CWD" ]; then
            TERMINAL_ID=$($_BUDDY_TIMEOUT osascript -e "
              tell application \"Ghostty\"
                repeat with t in terminals of every tab of every window
                  if working directory of t is \"$HOOK_CWD\" then
                    return id of t
                  end if
                end repeat
              end tell
            " 2>/dev/null)
        fi
        if [ -z "$TERMINAL_ID" ]; then
            TERMINAL_ID=$($_BUDDY_TIMEOUT osascript -e '
              tell application "Ghostty"
                set t to selected tab of front window
                set term to focused terminal of t
                return id of term
              end tell
            ' 2>/dev/null)
        fi
        if [ -n "$TERMINAL_ID" ]; then
            mkdir -p "$TERMINAL_CACHE_DIR" 2>/dev/null
            echo "$TERMINAL_ID" > "$TERMINAL_CACHE"
        fi
    fi
fi

# Build and send socket message
HOOK_INPUT="$HOOK_INPUT" python3 - "$SOCKET_PATH" "$TERMINAL_ID" "$AGY_PID" <<'PYEOF'
import sys, json, socket, time, subprocess, os

sock_path = sys.argv[1]
terminal_id = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
agy_pid_str = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else ""

try:
    d = json.loads(os.environ.get("HOOK_INPUT", "{}"))
except Exception:
    sys.exit(0)

hook = d.get("hookEventName") or d.get("hook_event_name") or ""
sid = d.get("conversationId") or d.get("session_id") or ""
if not sid:
    sys.exit(0)

cwd = d.get("cwd") or ""
if not cwd:
    ws = d.get("workspacePaths")
    if isinstance(ws, list) and ws:
        cwd = str(ws[0])

transcript_path = d.get("transcriptPath") or ""
model_name = d.get("modelName") or ""
if model_name == "auto":
    model_name = ""

tool_call = d.get("toolCall") if isinstance(d.get("toolCall"), dict) else {}
tool = tool_call.get("name") or ""
tool_args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
desc = (
    tool_args.get("toolSummary")
    or tool_args.get("Description")
    or tool_args.get("description")
    or ""
)

event_map = {
    "SessionStart":   "session_start",
    "PreInvocation":  "thinking",
    "PreToolUse":     "tool_start",
    "PostToolUse":    "tool_end",
    "PostInvocation": "thinking",
    "Stop":           "task_complete",
}
event = event_map.get(hook, "idle")

# User-canceled stop shouldn't fire task_complete sound/notification
if hook == "Stop":
    term_reason = d.get("terminationReason") or ""
    if term_reason in ("USER_CANCELED", "TERMINAL_CUSTOM_HOOK"):
        event = "idle"

msg = {
    "session_id": sid,
    "event": event,
    "timestamp": int(time.time()),
    "source": "agy",
}
if agy_pid_str.isdigit():
    msg["pid"] = int(agy_pid_str)
if tool:
    msg["tool"] = tool
if cwd:
    msg["cwd"] = cwd
if terminal_id:
    msg["terminal_id"] = terminal_id
if desc:
    msg["description"] = str(desc)
if transcript_path:
    msg["transcript_path"] = transcript_path
if model_name:
    msg["model"] = model_name

payload = json.dumps(msg, ensure_ascii=False) + "\n"

try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.5)
    s.connect(sock_path)
    s.sendall(payload.encode("utf-8"))
    s.close()
except Exception:
    pass

# Inject Ghostty tab title on SessionStart
if hook == "SessionStart" and cwd:
    label = os.path.basename(cwd)
    script = f'''
      tell application "Ghostty"
        repeat with t in terminals of every tab of every window
          if working directory of t is "{cwd}" and name of t does not contain "●" then
            perform action "set_tab_title:●{label}" on t
            return
          end if
        end repeat
      end tell
    '''
    subprocess.Popen(["osascript", "-e", script],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PYEOF

printf '{}'
exit 0
