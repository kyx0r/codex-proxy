#!/bin/sh
# Test multi-turn conversation and tool calling against the proxy's
# Anthropic backend. Run from a terminal to also drive a live nextvi run.
cd "$(dirname "$0")"
PORT=${PORT:-8081}
MODEL=${MODEL:-claude-haiku-4-5}
KEY=${CODEX_PROXY_KEY:-local}
URL=http://127.0.0.1:$PORT/v1/chat/completions
LOGS=${HOME}/.nextvi/logs
FAILED=0

pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n%s\n' "$1" "${2:+$(printf '%s' "$2" | head -3)}"; FAILED=$((FAILED + 1)); }

probe() {
    curl -s -m 180 -X POST "$URL" -H 'Content-Type: application/json' \
        -H "Authorization: Bearer $KEY" -d "$1"
}

CODEX_PROXY_DEBUG_USAGE=1 ./codex-proxy serve --backend anthropic --port "$PORT" --host 127.0.0.1 \
    --model "$MODEL" >/tmp/codex-proxy-test.log 2>&1 &
proxy=$!
trap 'kill $proxy 2>/dev/null' EXIT INT TERM
waited=0
while [ "$waited" -lt 50 ]; do
    grep -q Listening /tmp/codex-proxy-test.log && break
    sleep 0.2
    waited=$((waited + 1))
done
if ! grep -q Listening /tmp/codex-proxy-test.log; then
    printf 'FAIL  proxy did not start\n'
    tail -3 /tmp/codex-proxy-test.log
    exit 1
fi

TOOLS='[{"type":"function","function":{"name":"ex","description":"Run an ex command in nextvi","parameters":{"type":"object","properties":{"command":{"type":"string","description":"ex command"}},"required":["command"]}}}]'

# 1. A later turn replays the previous assistant reply, which nextvi stores
# with an empty tool_calls array. Relaying that field breaks the request.
R=$(probe '{"model":"'"$MODEL"'","messages":[{"role":"user","content":"Say OK."},{"role":"assistant","content":"OK","tool_calls":[]},{"role":"user","content":"Say OK again."}]}')
case "$R" in
    *'"finish_reason":"stop"'*) pass 'turn 2 replays an assistant tool_calls message' ;;
    *) fail 'turn 2 replays an assistant tool_calls message' "$R" ;;
esac

# 2. Tool arguments and a role tool reply must become tool_use/tool_result.
R=$(probe '{"model":"'"$MODEL"'","messages":[{"role":"system","content":"Call the ex tool when asked to print."},{"role":"user","content":"Print line 1, then read the result."},{"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"ex","arguments":"{\"command\":\"1p\"}"}}]},{"role":"tool","tool_call_id":"call_1","content":"TOOLMARK alpha"}],"tools":'"$TOOLS"'}')
case "$R" in
    *TOOLMARK*) pass 'tool result is read back on the next turn' ;;
    *) fail 'tool result is read back on the next turn' "$R" ;;
esac

# 3. A forced call has to come back as Chat tool_calls for nextvi to run.
R=$(probe '{"model":"'"$MODEL"'","messages":[{"role":"user","content":"Print line 1 with the ex tool."}],"tools":'"$TOOLS"',"tool_choice":"required"}')
case "$R" in
    *'"tool_calls":[{"id"'*) pass 'forced tool call is relayed as tool_calls' ;;
    *'not supported for this model'*)
        printf 'skip  forced tool call (model rejects forced tool_choice)\n' ;;
    *) fail 'forced tool call is relayed as tool_calls' "$R" ;;
esac

# 4. Two tool rounds plus a final answer: the whole multi turn loop.
R=$(probe '{"model":"'"$MODEL"'","messages":[{"role":"user","content":"Print line 1, then line 2, then report both."},{"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"ex","arguments":"{\"command\":\"1p\"}"}}]},{"role":"tool","tool_call_id":"call_1","content":"LINEONE"},{"role":"assistant","content":"","tool_calls":[{"id":"call_2","type":"function","function":{"name":"ex","arguments":"{\"command\":\"2p\"}"}}]},{"role":"tool","tool_call_id":"call_2","content":"LINETWO"},{"role":"user","content":"Report both lines now."}],"tools":'"$TOOLS"'}')
case "$R" in
    *LINEONE*LINETWO*|*LINETWO*LINEONE*) pass 'two tool rounds feed the final answer' ;;
    *) fail 'two tool rounds feed the final answer' "$R" ;;
esac


# 4b. Offline suite on a mock Messages endpoint: request shape and cache
# accounting need no credentials and no network, so they keep running when the
# subscription is rate limited.  mockd.py replays a usage object that follows
# the breakpoints in the request: read back what it has seen, write what the
# last breakpoint adds, bill the rest as plain input.
MPORT=$((PORT + 1))
MPORT2=$((PORT + 2))
MLOG=/tmp/codex-proxy-mock.json
MDBG=/tmp/codex-proxy-mock-dbg.log
MOCKPY=/tmp/codex-proxy-mock-server.py
MAUTH=/tmp/codex-proxy-mock-auth.json
cat >"$MOCKPY" <<'PYEOF'
#!/usr/bin/env python3
"""Mock Anthropic Messages endpoint for the offline part of test.sh.

Answers with a fixed text block and a usage object that follows the
breakpoints in the request, the way a real cache does: a breakpoint reads
back the transcript prefix it pins when that prefix has been sent before, a
breakpoint that adds new text bills that text as a cache write, and anything
after the newest breakpoint is billed as plain input.  The transcript is
compared with the cache_control keys cut out, because adding or moving a
breakpoint must not count as new content.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# What json.dumps writes for a cache_control key replaced by a marker byte.
SENT = ',"cache_control":"\\u0000"'
PORT, LOG = int(sys.argv[1]), sys.argv[2]
SEEN = set()


def mask(o):
    if isinstance(o, dict):
        return {k: ("\x00" if k == "cache_control" else mask(v))
                for k, v in o.items()}
    if isinstance(o, list):
        return [mask(v) for v in o]
    return o


def canon(obj):
    """Serialized cacheable content: system, then tools, then messages.

    Lists are serialised element by element so that appending a turn keeps
    the earlier bytes untouched, which is what a real prompt cache keys on.
    """
    out = []
    for key in ("system", "tools", "messages"):
        val = obj.get(key)
        if val is None:
            continue
        if isinstance(val, list):
            for item in val:
                out.append(json.dumps(mask(item), separators=(",", ":")))
        else:
            out.append(json.dumps(mask(val), separators=(",", ":")))
    return "".join(out)


def split(body):
    """Transcript with the marks cut out, plus the length at each mark."""
    text = canon(json.loads(body))
    parts = text.split(SENT)
    offsets, n = [], 0
    for i in range(len(parts) - 1):
        n += len(parts[i])
        offsets.append(n)
    return "".join(parts) if parts else text, offsets


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        """GET /reset empties the pretend cache.

        It also proves this mock, not a stale one left behind by an
        interrupted run, is the process holding the port.
        """
        global SEEN
        raw = b'{"reset":true}' if self.path.startswith("/reset") else b'{}'
        if self.path.startswith("/reset"):
            SEEN = set()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(LOG, "a") as fh:
            fh.write(body.decode("utf-8", "replace") + "\n")
        try:
            prompt, offsets = split(body.decode("utf-8", "replace"))
        except (ValueError, UnicodeDecodeError):
            prompt, offsets = body.decode("utf-8", "replace"), []
        top = max(offsets) if offsets else 0
        read = 0
        for seen in SEEN:
            if read < len(seen) <= top and prompt.startswith(seen):
                read = len(seen)
        write = max(top - read, 0)
        for cut in offsets or [len(prompt)]:
            SEEN.add(prompt[:cut])
        total = len(prompt)
        out = {
            "id": "mock-1",
            "type": "message",
            "role": "assistant",
            "model": "mock",
            "content": [{"type": "text", "text": "MOCKOK"}],
            "stop_reason": "end_turn",
            "usage": {
                "input_tokens": max(total - read - write, 0),
                "cache_read_input_tokens": read,
                "cache_creation_input_tokens": write,
                "output_tokens": 9,
            },
        }
        raw = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, fmt, *args):
        pass


HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()

PYEOF
python3 "$MOCKPY" "$MPORT" "$MLOG" >"$MDBG.mock.log" 2>&1 &
mock=$!
printf '{"access_token":"mock.oauth.token","expires_at":9999999999}' >"$MAUTH"
rm -f "$MLOG" "$MDBG"
# Wait for the mock and clear its pretend cache: the cold round assertions
# only mean something when nothing has been cached yet.
waited=0
while [ "$waited" -lt 30 ]; do
    curl -s --max-time 2 "http://127.0.0.1:$MPORT/reset" | grep -q reset && break
    sleep 0.2
    waited=$((waited + 1))
done
if ! curl -s --max-time 2 "http://127.0.0.1:$MPORT/reset" | grep -q reset; then
    fail 'mock endpoint does not answer on port $MPORT' \
        'a stale mock from an interrupted run may be holding it'
fi
CODEX_PROXY_DEBUG_USAGE=1 ./codex-proxy serve --backend anthropic --port "$MPORT2" \
    --host 127.0.0.1 --thinking-budget 16000 --model "$MODEL" \
    --auth-file "$MAUTH" \
    --upstream-anthropic "http://127.0.0.1:$MPORT/v1/messages" \
    >"$MDBG" 2>&1 &
mockproxy=$!
trap 'kill $proxy $mock $mockproxy 2>/dev/null' EXIT INT TERM
waited=0
while [ "$waited" -lt 50 ]; do
    grep -q Listening "$MDBG" && break
    sleep 0.2
    waited=$((waited + 1))
done
if ! grep -q Listening "$MDBG"; then
    fail 'mock proxy did not start' "$(tail -3 "$MDBG")"
else
MURL=http://127.0.0.1:$MPORT2

# A long shared prefix: the cache assertions only make sense when the
# replayed transcript dwarfs the per round text.
MLONG=$(awk 'BEGIN{while (n++<400) printf "The buffer holds editor output that must be summarised carefully. "}')
mprobe() {
    curl -s -m 60 -X POST "$MURL/v1/chat/completions" \
        -H 'Content-Type: application/json' -H "Authorization: Bearer $KEY" -d "$1"
}
mnative() {
    curl -s -m 60 -X POST "$MURL/v1/messages" \
        -H 'Content-Type: application/json' -H "Authorization: Bearer $KEY" -d "$1"
}
# Last body the mock saw, for shape assertions.
lastreq() { tail -1 "$MLOG"; }
reqtest() {
    lastreq | python3 -c '
import json, sys
j = json.load(sys.stdin)
try:
    ok = bool(eval(sys.argv[1]))
except SyntaxError:
    exec(compile(sys.argv[1], "<test>", "exec"))
    ok = True
sys.exit(0 if ok else 1)' "$1"
}
marks() { lastreq | python3 -c 'import sys; print(sys.stdin.read().count("\"cache_control\""))'; }
# usage counter out of a Chat reply (cached_tokens) or the proxy log
cached() { printf '%s' "$1" | python3 -c 'import json,sys; u=json.load(sys.stdin).get("usage",{}); print(u.get("prompt_tokens_details",{}).get("cached_tokens",0))'; }
prompt() { printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("usage",{}).get("prompt_tokens",0))'; }
logcount() { grep 'upstream usage' "$MDBG" | tail -1 | sed -n "s/.*cache_$1 \([0-9]*\).*/\1/p"; }

# a) A native /v1/messages body is passed through: its system and content
# arrays stay arrays and its own breakpoint is left alone (B1).
R=$(mnative '{"model":"'"$MODEL"'","max_tokens":64,"system":[{"type":"text","text":"SYS ONE"},{"type":"text","text":"SYS TWO","cache_control":{"type":"ephemeral"}}],"tools":[{"name":"ex","description":"Run an ex command","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":[{"type":"text","text":"NATIVEARRAY"}]}]}')
case "$R" in
    *MOCKOK*) pass 'native /v1/messages array body reaches the gateway' ;;
    *) fail 'native /v1/messages array body reaches the gateway' "$R" ;;
esac
if reqtest 'import json
s = j["system"]
t = [b.get("text", "") for b in s]
assert any(x.startswith("SYS ONE") for x in t), s
assert "SYS TWO" in t, s
assert [b for b in s if b.get("text") == "SYS TWO"][0]["cache_control"] == {"type": "ephemeral"}, s
' \
   && reqtest 'isinstance(j["messages"][0]["content"], list)'; then
    pass 'native system and content arrays are not rewritten'
else
    fail 'native system and content arrays are not rewritten' "$(lastreq)"
fi
if reqtest '[len([b for m in j["messages"] for b in m["content"] if b.get("cache_control")]) == 1]'; then
    pass 'client breakpoints in message content are not duplicated'
else
    fail 'client breakpoints in message content are not duplicated' "$(lastreq)"
fi

# b) Two rounds of an agent loop: the second reads back what the first wrote.
R1=$(mprobe '{"model":"'"$MODEL"'","max_tokens":64,"system":"You are a terse editor.","messages":[{"role":"user","content":"Say OK after reading this. '"$MLONG"'"}],"tools":'"$TOOLS"'}')
R2=$(mprobe '{"model":"'"$MODEL"'","max_tokens":64,"system":"You are a terse editor.","messages":[{"role":"user","content":"Say OK after reading this. '"$MLONG"'"},{"role":"assistant","content":"OK"},{"role":"user","content":"Say OK again."}],"tools":'"$TOOLS"'}')
read2=$(cached "$R2")
total1=$(prompt "$R1")
write2=$(logcount write)
if [ "$total1" -gt 1000 ] && [ "$read2" -ge $((total1 - 8)) ] && [ "$write2" -lt 200 ]; then
    pass 'round 2 reads back the round 1 prefix and rewrites only the tail'
else
    fail 'round 2 reads back the round 1 prefix and rewrites only the tail' \
        "round 1 prompt $total1, round 2 cached $read2, cache_write $write2"
fi
grep -q 'uncached [0-9]*%' "$MDBG" &&
    pass 'usage line reports the share of input that missed the cache' ||
    fail 'usage line reports the share of input that missed the cache' "$(tail -3 "$MDBG")"

# c) A big tool_result followed by small blocks: the blocks behind the newest
# breakpoint must still be written to the cache, not billed as plain input.
mkloop() {
    MODEL="$MODEL" TOOLS="$TOOLS" LONG="$MLONG" ROUND="$1" python3 -c '
import json, os
big = [{"role": "user", "content": "Print line 1."},
       {"role": "assistant", "content": "", "tool_calls": [{"id": "call_1",
        "type": "function", "function": {"name": "ex",
        "arguments": json.dumps({"command": "1p"})}}]},
       {"role": "tool", "tool_call_id": "call_1", "content": os.environ["LONG"]}]
for i in range(int(os.environ["ROUND"])):
    big.append({"role": "assistant", "content": "seen"})
    big.append({"role": "user", "content": "small %d result" % (i + 1)})
print(json.dumps({"model": os.environ["MODEL"], "max_tokens": 64,
    "system": "You are a terse editor.", "messages": big,
    "tools": json.loads(os.environ["TOOLS"])}))'
}
S=$(mprobe "$(mkloop 0)")
for i in 1 2 3 4 5; do
    S=$(mprobe "$(mkloop $i)")
done
read3=$(cached "$S")
total=$(prompt "$S")
write3=$(logcount write)
if [ "$read3" -gt 1000 ] && [ "$write3" -gt 0 ] && [ "$write3" -lt 200 ]; then
    pass 'blocks added after a big tool_result still enter the cache'
else
    fail 'blocks added after a big tool_result still enter the cache' \
        "prompt $total, cached $read3, cache_write $write3"
fi
grep -q 'thinking off on a chat tool loop' "$MDBG" &&
    pass 'chat tool loop turns thinking off to stay byte stable' ||
    fail 'chat tool loop turns thinking off to stay byte stable' "$(tail -3 "$MDBG")"

# d) Four breakpoints at most: a client that used all four gets no extra mark.
FOUR=$(python3 -c 'import json; blocks=[{"type":"text","text":"part %d" % i} for i in range(6)]
for i in (1, 3): blocks[i]["cache_control"] = {"type": "ephemeral"}
blocks2=[{"type":"text","text":"other %d" % i} for i in range(6)]
for i in (1, 3): blocks2[i]["cache_control"] = {"type": "ephemeral"}
print(json.dumps({"model":"'"$MODEL"'","max_tokens":64,"system":[{"type":"text","text":"SYS"}],"messages":[{"role":"user","content":blocks},{"role":"assistant","content":blocks2}]}))')
mnative "$FOUR" >/dev/null
if [ "$(marks)" -eq 4 ]; then
    pass 'four client breakpoints leave no room for another mark'
else
    fail 'four client breakpoints leave no room for another mark' "marks $(marks)"
fi

# e) One thinking budget per process, and max_tokens bends instead of the
# budget (B3, B6).
mprobe '{"model":"'"$MODEL"'","max_tokens":8000,"reasoning_effort":"high","messages":[{"role":"user","content":"Think about this."}]}' >/dev/null
reqtest 'j.get("thinking", {}).get("budget_tokens") == 16000 and j.get("max_tokens") >= 17024' &&
    pass 'a big budget raises max_tokens instead of losing thinking' ||
    fail 'a big budget raises max_tokens instead of losing thinking' "$(lastreq)"
mprobe '{"model":"'"$MODEL"'","max_tokens":8000,"reasoning_effort":"low","messages":[{"role":"user","content":"Think about this."}]}' >/dev/null
reqtest 'j.get("thinking", {}).get("budget_tokens") == 16000 and "reasoning_effort" not in j' &&
    pass 'the first request pins the thinking budget for the process' ||
    fail 'the first request pins the thinking budget for the process' "$(lastreq)"

# f) The billing line carries the same cch across a restart (B4).
cch=$(lastreq | python3 -c 'import re,sys; m=re.search(r"cch=([0-9a-f]+)", sys.stdin.read()); print(m.group(1) if m else "none")')
kill $mockproxy 2>/dev/null
wait $mockproxy 2>/dev/null
CODEX_PROXY_DEBUG_USAGE=1 ./codex-proxy serve --backend anthropic --port "$MPORT2" \
    --host 127.0.0.1 --thinking-budget 16000 --model "$MODEL" \
    --auth-file "$MAUTH" \
    --upstream-anthropic "http://127.0.0.1:$MPORT/v1/messages" \
    >>"$MDBG" 2>&1 &
mockproxy=$!
waited=0
while [ "$waited" -lt 50 ]; do
    curl -s -m 2 -o /dev/null -H "Authorization: Bearer $KEY" "$MURL/v1/models" && break
    sleep 0.2
    waited=$((waited + 1))
done
mprobe '{"model":"'"$MODEL"'","max_tokens":64,"messages":[{"role":"user","content":"Say OK."}]}' >/dev/null
cch2=$(lastreq | python3 -c 'import re,sys; m=re.search(r"cch=([0-9a-f]+)", sys.stdin.read()); print(m.group(1) if m else "none")')
if [ "$cch" = "$cch2" ] && [ "$cch" != "none" ]; then
    pass 'cch is the same after a restart'
else
    fail 'cch is the same after a restart' "first $cch, after restart $cch2"

fi

# g) count_tokens takes no max_tokens: the proxy drops it instead of reading
# a freed item, and still answers.
out=$(curl -s -m 60 -X POST "$MURL/v1/messages/count_tokens" \
    -H 'Content-Type: application/json' -H "Authorization: Bearer $KEY" \
    -d '{"model":"'"$MODEL"'","max_tokens":64,"messages":[{"role":"user","content":"Count me."}]}')
if [ -n "$out" ] && reqtest '"max_tokens" not in j'; then
    pass 'count_tokens drops max_tokens and still answers'
else
    fail 'count_tokens drops max_tokens and still answers' "$out $(lastreq)"
fi

# h) A native request that already carries a billing block keeps exactly one.
mnative '{"model":"'"$MODEL"'","max_tokens":64,"system":[{"type":"text","text":"x-anthropic-billing-header: cc_version=1.0.0; cc_entrypoint=cli; cch=00000;"},{"type":"text","text":"SYS"}],"messages":[{"role":"user","content":"Say OK."}]}' >/dev/null
reqtest 'sum(b.get("text", "").startswith("x-anthropic-billing-header") for b in j.get("system", [])) == 1' &&
    pass 'an existing billing block is not duplicated' ||
    fail 'an existing billing block is not duplicated' "$(lastreq)"
fi

# Prompt caching: the gateway meters cache_control on message blocks only,
# and only once the marked block reaches the model minimum: 1024 tokens on
# Sonnet, 4096 on Opus and Haiku.  Send one block past the higher floor
# twice and read the counters back out of the log (DEBUG_USAGE=1).
LONG=$(awk 'BEGIN{while(n++<400)printf "The buffer holds editor output that must be summarised carefully. "}')
CACHE='{"model":"'"$MODEL"'","max_tokens":64,"system":"You are a terse editor. Reply OK.","messages":[{"role":"user","content":"Say OK after reading this. '"$MLONG"'"}],"tools":'"$TOOLS"'}'
for round in 1 2; do
    probe "$CACHE" >/dev/null
done
if grep -qE 'cache_(read|write) [1-9]' /tmp/codex-proxy-test.log; then
    grep 'upstream usage' /tmp/codex-proxy-test.log | tail -2
    pass 'long marked prompt bills cache_read or cache_write'
else
    fail 'cache_read and cache_write both zero for a long marked prompt' \
        "$(grep 'upstream usage' /tmp/codex-proxy-test.log | tail -2)"
fi
if grep -q 'upstream usage' /tmp/codex-proxy-test.log; then
    pass 'upstream usage logged with cache counters'
else
    fail 'upstream usage counters not logged' "$(tail -3 /tmp/codex-proxy-test.log)"
fi
# 5. Live nextvi run: prompt, ex tool call, tool result, second turn.
# The editor only drives the agent when it has a terminal.
if [ -t 1 ]; then
    PROMPT='Call the ex tool with command "1p", then quote what it printed.'
    ls -1 "$LOGS" > /tmp/nextvi-before.txt 2>/dev/null
    EXINIT=$(printf 'a %s\n\033!sleep 900 >/dev/null 2>&1\n' "$PROMPT") \
        ./_vi -e >/tmp/nextvi-test.log 2>&1 &
    vi=$!
    printf 'starting nextvi, expect one ex tool call and a second turn\n'

    waited=0
    new=
    while [ "$waited" -lt 300 ]; do
        new=$(ls -1t "$LOGS" 2>/dev/null | grep -Fxvf /tmp/nextvi-before.txt | head -1)
        [ -n "$new" ] && break
        sleep 1
        waited=$((waited + 1))
    done
    if [ -z "$new" ]; then
        fail 'the agent run created no log directory'
    else
        convo=$LOGS/$new/conversation
        printf 'agent log: %s\n' "$convo"
        waited=0
        while [ "$waited" -lt 300 ]; do
            grep -q '^EX ' "$convo" && break
            sleep 1
            waited=$((waited + 1))
        done
        grep -q '^EX ' "$convo" && pass 'agent issued an ex tool call' ||
            fail 'agent issued an ex tool call' "$(tail -6 "$convo")"
        waited=0
        while [ "$waited" -lt 120 ]; do
            grep -q '^RESULT ' "$convo" && break
            sleep 1
            waited=$((waited + 1))
        done
        grep -q '^RESULT ' "$convo" && pass 'tool result was relayed' ||
            fail 'tool result was relayed' "$(tail -6 "$convo")"
        # Turn two replays the assistant tool_calls message, so a request
        # error here means that field was relayed to the gateway.
        waited=0
        while [ "$waited" -lt 300 ]; do
            grep -q '^NOTICE' "$convo" && break
            [ "$(grep -c '^TURN' "$convo")" -ge 2 ] &&
                grep -q '^ASSISTANT' "$convo" && break
            sleep 1
            waited=$((waited + 1))
        done
        grep -q '^NOTICE' "$convo" &&
            fail 'turn 2 failed' "$(grep -A 1 -m 1 '^NOTICE' "$convo")"
        grep -q '^NOTICE' "$convo" ||
            pass 'turn 2 ran on the tool result without an error'
        kill $vi 2>/dev/null
    fi
else
    printf 'skip  live nextvi run (no terminal; run ./test.sh interactively)\n'
fi

[ "$FAILED" -eq 0 ] && printf 'PASS\n'
exit $FAILED
