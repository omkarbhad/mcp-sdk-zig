#!/usr/bin/env bash
# Drive the streamable-HTTP server with curl and assert wire-shape
# compliance. Exits 0 on success, prints a `FAIL: ...` line and exits
# non-zero on the first mismatch.
#
# Usage: scripts/validate_http.sh [path/to/http-server]

set -uo pipefail

BIN="${1:-zig-out/bin/http-server}"
if [ ! -x "$BIN" ]; then
    echo "FAIL: server binary not found at $BIN. Run 'zig build install' first." >&2
    exit 2
fi

# ---- Spawn the server, capture its stdout (port) ----
SERVER_OUT=$(mktemp)
SERVER_ERR=$(mktemp)
"$BIN" >"$SERVER_OUT" 2>"$SERVER_ERR" &
SERVER_PID=$!
trap 'kill -9 $SERVER_PID 2>/dev/null; wait $SERVER_PID 2>/dev/null; rm -f "$SERVER_OUT" "$SERVER_ERR"' EXIT

# Wait up to 5s for the port line.
PORT=""
for _ in $(seq 1 50); do
    if [ -s "$SERVER_OUT" ]; then
        PORT=$(head -1 "$SERVER_OUT" | tr -d '[:space:]')
        break
    fi
    sleep 0.1
done

if [ -z "$PORT" ]; then
    echo "FAIL: server did not print a port within 5 s" >&2
    cat "$SERVER_ERR" >&2
    exit 1
fi

URL="http://127.0.0.1:$PORT/"
echo "validate_http: server on $URL" >&2

CURL=(curl -sS --max-time 5)
PASS_COUNT=0

assert() {
    if eval "$1"; then
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "FAIL: $2" >&2
        exit 1
    fi
}

# ---- Test 1: GET without session id -> 400 ----
GET_NO_SESSION_STATUS=$("${CURL[@]}" -o /dev/null -w '%{http_code}' "$URL")
assert "[ \"$GET_NO_SESSION_STATUS\" = \"400\" ]" \
    "GET without session id should return 400, got $GET_NO_SESSION_STATUS"

# ---- Test 2: POST initialize ----
INIT_BODY='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'

# Capture response + headers (-i prepends headers).
INIT_RESPONSE=$("${CURL[@]}" -i \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d "$INIT_BODY" \
    "$URL")

INIT_STATUS=$(echo "$INIT_RESPONSE" | head -1 | awk '{print $2}')
assert "[ \"$INIT_STATUS\" = \"200\" ]" \
    "initialize should 200, got $INIT_STATUS"

# Extract session id (case-insensitive header match).
SESSION_ID=$(echo "$INIT_RESPONSE" | grep -i '^Mcp-Session-Id:' | head -1 | sed 's/^[Mm]cp-[Ss]ession-[Ii]d:[[:space:]]*//' | tr -d '\r')
assert "[ -n \"$SESSION_ID\" ]" \
    "initialize response must include Mcp-Session-Id header"

# Body should be the JSON-RPC response with the negotiated version.
INIT_BODY_TXT=$(echo "$INIT_RESPONSE" | awk 'BEGIN{body=0} /^\r?$/{body=1; next} body{print}')
assert "echo \"\$INIT_BODY_TXT\" | grep -q '\"protocolVersion\"'" \
    "initialize body must contain protocolVersion"
assert "echo \"\$INIT_BODY_TXT\" | grep -q '\"serverInfo\"'" \
    "initialize body must contain serverInfo"

# ---- Test 3: Reusing the session id works ----
INITED_NOTE='{"jsonrpc":"2.0","method":"notifications/initialized"}'
INITED_STATUS=$("${CURL[@]}" -o /dev/null -w '%{http_code}' \
    -H "Content-Type: application/json" \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -d "$INITED_NOTE" \
    "$URL")
assert "[ \"$INITED_STATUS\" = \"202\" ]" \
    "notifications/initialized should 202, got $INITED_STATUS"

# ---- Test 4: tools/list returns the registered tools ----
TOOLS_BODY='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
TOOLS_RESPONSE=$("${CURL[@]}" \
    -H "Content-Type: application/json" \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -d "$TOOLS_BODY" \
    "$URL")
assert "echo \"\$TOOLS_RESPONSE\" | grep -q '\"add\"'" \
    "tools/list must include 'add' tool"
assert "echo \"\$TOOLS_RESPONSE\" | grep -q '\"noisy\"'" \
    "tools/list must include 'noisy' tool"
assert "echo \"\$TOOLS_RESPONSE\" | grep -q '\"inputSchema\"'" \
    "tools/list must include inputSchema for each tool"

# ---- Test 5: tools/call (single-frame, application/json) ----
ADD_BODY='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"add","arguments":{"a":2,"b":3}}}'
ADD_RESPONSE=$("${CURL[@]}" -i \
    -H "Content-Type: application/json" \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -d "$ADD_BODY" \
    "$URL")

ADD_CT=$(echo "$ADD_RESPONSE" | grep -i '^Content-Type:' | head -1 | tr -d '\r')
assert "echo \"\$ADD_CT\" | grep -qi 'application/json'" \
    "single-frame response should be application/json, got: $ADD_CT"

ADD_BODY_TXT=$(echo "$ADD_RESPONSE" | awk 'BEGIN{body=0} /^\r?$/{body=1; next} body{print}')
assert "echo \"\$ADD_BODY_TXT\" | grep -q '\"text\":\"5\"'" \
    "add(2,3) must return text=5, got body: $ADD_BODY_TXT"

# ---- Test 6: tools/call with notifications -> SSE ----
NOISY_BODY='{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"noisy"}}'
NOISY_RESPONSE=$("${CURL[@]}" -i \
    -H "Content-Type: application/json" \
    -H "Accept: text/event-stream" \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -d "$NOISY_BODY" \
    "$URL")

NOISY_CT=$(echo "$NOISY_RESPONSE" | grep -i '^Content-Type:' | head -1 | tr -d '\r')
assert "echo \"\$NOISY_CT\" | grep -qi 'text/event-stream'" \
    "multi-frame response should be text/event-stream, got: $NOISY_CT"

NOISY_BODY_TXT=$(echo "$NOISY_RESPONSE" | awk 'BEGIN{body=0} /^\r?$/{body=1; next} body{print}')

# Count `id:` lines — one per event. We expect 4 events (2 logs +
# 1 progress + 1 result).
EVENT_COUNT=$(echo "$NOISY_BODY_TXT" | grep -c '^id: ')
assert "[ \"$EVENT_COUNT\" = \"4\" ]" \
    "noisy SSE should emit 4 events, got $EVENT_COUNT. Body: $NOISY_BODY_TXT"

assert "echo \"\$NOISY_BODY_TXT\" | grep -q 'notifications/message'" \
    "SSE body must include logging notifications"
assert "echo \"\$NOISY_BODY_TXT\" | grep -q 'notifications/progress'" \
    "SSE body must include progress notification"

# ---- Test 7: Unknown session id -> 404 ----
UNKNOWN_STATUS=$("${CURL[@]}" -o /dev/null -w '%{http_code}' \
    -H "Content-Type: application/json" \
    -H "Mcp-Session-Id: bogus-session-id" \
    -d "$TOOLS_BODY" \
    "$URL")
assert "[ \"$UNKNOWN_STATUS\" = \"404\" ]" \
    "unknown session id should 404, got $UNKNOWN_STATUS"

# ---- Test 8: PUT/DELETE etc. -> 405 ----
PUT_STATUS=$("${CURL[@]}" -X PUT -o /dev/null -w '%{http_code}' "$URL")
assert "[ \"$PUT_STATUS\" = \"405\" ]" \
    "PUT should 405, got $PUT_STATUS"

# ---- Test 9: Empty POST body -> 400 ----
EMPTY_STATUS=$("${CURL[@]}" -X POST -o /dev/null -w '%{http_code}' \
    -H "Content-Length: 0" \
    "$URL")
assert "[ \"$EMPTY_STATUS\" = \"400\" ]" \
    "empty POST should 400, got $EMPTY_STATUS"

# ---- Test 10: Malformed JSON -> JSON-RPC parse error response ----
BAD_JSON_RESPONSE=$("${CURL[@]}" \
    -H "Content-Type: application/json" \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -d 'not json' \
    "$URL")
assert "echo \"\$BAD_JSON_RESPONSE\" | grep -q '\"code\":-32700'" \
    "malformed JSON should return JSON-RPC -32700 (Parse error), got: $BAD_JSON_RESPONSE"

# ---- Test 11: GET with valid session id -> 200 SSE (long-poll) ----
# We pass Last-Event-ID so the server takes the long-poll path. With
# nothing to send, it returns an empty body after the spin budget.
GET_RESPONSE=$("${CURL[@]}" -i \
    -H "Mcp-Session-Id: $SESSION_ID" \
    -H "Last-Event-ID: 100" \
    "$URL")
GET_STATUS=$(echo "$GET_RESPONSE" | head -1 | awk '{print $2}')
assert "[ \"$GET_STATUS\" = \"200\" ]" \
    "GET with session should 200 with SSE body, got $GET_STATUS"
GET_CT=$(echo "$GET_RESPONSE" | grep -i '^Content-Type:' | head -1 | tr -d '\r')
assert "echo \"\$GET_CT\" | grep -qi 'text/event-stream'" \
    "GET response must be text/event-stream, got: $GET_CT"

echo "OK: $PASS_COUNT assertions passed"
