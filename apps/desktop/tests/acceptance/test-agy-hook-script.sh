#!/bin/bash
# Acceptance Test: agy Hook Script (hooks/agy-buddy-hook.sh)
# Runs the Antigravity CLI hook against a private socket (BUDDY_SOCKET_PATH) and a
# private terminal-id cache (BUDDY_TERMINAL_CACHE_DIR, pre-seeded so the Ghostty
# osascript lookup is skipped) — never touches the live /tmp/claude-buddy.sock.
#
# Core contract (C-AGY-ROOT-ONLY): child conversations (rootConversationId ≠
# conversationId) never reach buddy — no cat, no task_complete sound — while root
# conversations keep the full event mapping. Payload shapes mirror real agy hooks.

PASS=0
FAIL=0
REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"   # apps/desktop/tests/acceptance → repo root
# AGY_HOOK_SCRIPT lets you point the suite at another copy (e.g. prove it fails on the old script).
HOOK_SCRIPT="${AGY_HOOK_SCRIPT:-$REPO_ROOT/hooks/agy-buddy-hook.sh}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SOCK="$WORK/buddy.sock"
CACHE="$WORK/terminals"
mkdir -p "$CACHE"

ROOT_ID="11111111-1111-4111-8111-111111111111"
CHILD_ID="22222222-2222-4222-8222-222222222222"
NOFIELD_ID="33333333-3333-4333-8333-333333333333"

# Pre-seeded terminal ids → the hook reads the cache instead of querying Ghostty.
echo "TERM-ROOT"    > "$CACHE/agy-$ROOT_ID"
echo "TERM-NOFIELD" > "$CACHE/agy-$NOFIELD_ID"

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

echo "=== Test: agy Hook Script ==="
echo "Hook script: $HOOK_SCRIPT"
echo ""

# ── Helper: run the hook with a payload, capture stdout/exit + first socket line ─
# Sets HOOK_STDOUT, HOOK_EXIT, HOOK_MSG (socket JSON line or empty).
run_hook() {
    local payload="$1"
    local out="$WORK/msg.txt"
    rm -f "$out"

    python3 - "$SOCK" "$out" <<'PYEOF' &
import sys, socket, os
sock_path, out_file = sys.argv[1], sys.argv[2]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(1)
srv.settimeout(1.5)
try:
    conn, _ = srv.accept()
    conn.settimeout(1.5)
    data = b""
    while b"\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            break
        data += chunk
    conn.close()
    line = data.decode().strip()
    if line:
        with open(out_file, "w") as f:
            f.write(line)
except socket.timeout:
    pass
finally:
    srv.close()
    try: os.unlink(sock_path)
    except: pass
PYEOF
    local server_pid=$!
    # Wait until the socket node exists (bound) instead of a fixed sleep.
    for _ in $(seq 1 50); do [ -S "$SOCK" ] && break; sleep 0.02; done

    HOOK_STDOUT="$(printf '%s' "$payload" | BUDDY_SOCKET_PATH="$SOCK" BUDDY_TERMINAL_CACHE_DIR="$CACHE" "$HOOK_SCRIPT" 2>"$WORK/stderr.txt")"
    HOOK_EXIT=$?
    wait "$server_pid" 2>/dev/null
    HOOK_MSG="$(cat "$out" 2>/dev/null || true)"
}

# ── Helpers over HOOK_MSG ───────────────────────────────────────────────────────
msg_field() { printf '%s' "$HOOK_MSG" | python3 -c "import sys,json; print(json.load(sys.stdin).get('$1',''))" 2>/dev/null; }
expect_field() { # name key expected
    local got; got="$(msg_field "$2")"
    if [ "$got" = "$3" ]; then pass "$1: $2='$3'"; else fail "$1: expected $2='$3', got '$got' (msg: '$HOOK_MSG')"; fi
}
expect_no_message() { # name
    if [ -z "$HOOK_MSG" ]; then pass "$1: nothing sent to buddy"; else fail "$1: unexpected socket message '$HOOK_MSG'"; fi
}
expect_silent_ok() { # stdout must be exactly {} and exit 0 (agy strict protojson contract)
    if [ "$HOOK_EXIT" -eq 0 ] && [ "$HOOK_STDOUT" = "{}" ]; then pass "stdout '{}' + exit 0"; else fail "expected stdout '{}' exit 0, got stdout='$HOOK_STDOUT' exit=$HOOK_EXIT"; fi
}

# ── Payload builders (shape captured from real agy hook invocations) ────────────
payload_stop() {        printf '{"hookEventName":"Stop","conversationId":"%s","rootConversationId":"%s","cwd":"/tmp/proj","workspacePaths":["/tmp/proj"],"modelName":"gemini-4-neon-medium","stepIdx":42%s}' "$1" "$2" "${3:-}"; }
payload_pretool() {     printf '{"hookEventName":"PreToolUse","conversationId":"%s","rootConversationId":"%s","cwd":"/tmp/proj","toolCall":{"id":"call_x","name":"run_command","args":{"toolSummary":"do thing"}}}' "$1" "$2"; }
payload_sessionstart() { printf '{"hookEventName":"SessionStart","conversationId":"%s","rootConversationId":"%s","cwd":"/tmp/proj"}' "$1" "$2"; }
payload_stop_nofield() { printf '{"hookEventName":"Stop","conversationId":"%s","cwd":"/tmp/proj","stepIdx":7}' "$1"; }

# ── Assertion 1: script exists, executable, parses ─────────────────────────────
echo "[1] hooks/agy-buddy-hook.sh exists, is executable and parses..."
if [ -f "$HOOK_SCRIPT" ] && [ -x "$HOOK_SCRIPT" ] && bash -n "$HOOK_SCRIPT" 2>/dev/null; then
    pass "script present, executable, bash -n ok"
else
    fail "script missing / not executable / syntax error at $HOOK_SCRIPT"
    exit 1
fi

# ── Assertion 2: no socket → '{}' exit 0 for root and child ────────────────────
echo "[2] No socket present: prints '{}' and exits 0 (root and child)..."
rm -f "$SOCK"
HOOK_STDOUT="$(payload_stop "$ROOT_ID" "$ROOT_ID" | BUDDY_SOCKET_PATH="$SOCK" BUDDY_TERMINAL_CACHE_DIR="$CACHE" "$HOOK_SCRIPT" 2>/dev/null)"; HOOK_EXIT=$?
expect_silent_ok
HOOK_STDOUT="$(payload_stop "$CHILD_ID" "$ROOT_ID" | BUDDY_SOCKET_PATH="$SOCK" BUDDY_TERMINAL_CACHE_DIR="$CACHE" "$HOOK_SCRIPT" 2>/dev/null)"; HOOK_EXIT=$?
expect_silent_ok

# ── Assertion 3: root Stop → task_complete ──────────────────────────────────────
echo "[3] Root Stop → event='task_complete', source='agy'..."
run_hook "$(payload_stop "$ROOT_ID" "$ROOT_ID")"
expect_field "root Stop" event "task_complete"
expect_field "root Stop" source "agy"
expect_field "root Stop" session_id "$ROOT_ID"
expect_silent_ok

# ── Assertion 4: child Stop → dropped (no cat, no sound) ───────────────────────
echo "[4] Child Stop (rootConversationId ≠ conversationId) → nothing sent..."
run_hook "$(payload_stop "$CHILD_ID" "$ROOT_ID")"
expect_no_message "child Stop"
expect_silent_ok

# ── Assertion 5: child PreToolUse → dropped ────────────────────────────────────
echo "[5] Child PreToolUse → nothing sent..."
run_hook "$(payload_pretool "$CHILD_ID" "$ROOT_ID")"
expect_no_message "child PreToolUse"
expect_silent_ok

# ── Assertion 6: child SessionStart → dropped (never registered as a session) ──
echo "[6] Child SessionStart → nothing sent (no session registered)..."
run_hook "$(payload_sessionstart "$CHILD_ID" "$ROOT_ID")"
expect_no_message "child SessionStart"
expect_silent_ok

# ── Assertion 7: root PreToolUse → tool_start with tool name ───────────────────
echo "[7] Root PreToolUse → event='tool_start', tool name forwarded..."
run_hook "$(payload_pretool "$ROOT_ID" "$ROOT_ID")"
expect_field "root PreToolUse" event "tool_start"
expect_field "root PreToolUse" tool "run_command"
expect_field "root PreToolUse" session_id "$ROOT_ID"

# ── Assertion 8: payload without rootConversationId → treated as root ──────────
echo "[8] Missing rootConversationId (older agy) → treated as root: Stop → task_complete..."
run_hook "$(payload_stop_nofield "$NOFIELD_ID")"
expect_field "no-field Stop" event "task_complete"
expect_field "no-field Stop" session_id "$NOFIELD_ID"

# ── Assertion 9: root Stop cancelled by user → idle (unchanged behaviour) ──────
echo "[9] Root Stop with terminationReason=USER_CANCELED → event='idle'..."
run_hook "$(payload_stop "$ROOT_ID" "$ROOT_ID" ',"terminationReason":"USER_CANCELED"')"
expect_field "user-canceled Stop" event "idle"

# ── Assertion 10: child hook leaves no terminal-cache entry ────────────────────
echo "[10] Child hook skips terminal-id lookup (no cache file written)..."
rm -f "$CACHE/agy-$CHILD_ID"
run_hook "$(payload_pretool "$CHILD_ID" "$ROOT_ID")"
if [ ! -e "$CACHE/agy-$CHILD_ID" ]; then pass "no cache file for child conversation"; else fail "child conversation wrote a terminal cache file"; fi

# ── Summary ─────────────────────────────────────────────────────────────────────
echo ""
echo "--- agy Hook Script Test Results: $PASS passed, $FAIL failed ---"
[ "$FAIL" -eq 0 ]
