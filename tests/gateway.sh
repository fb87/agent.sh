#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-gateway-test.XXXXXXXX")
gw=""
cleanup() { [[ -n "${gw:-}" ]] && kill "$gw" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT

cat >"$tmp/fake-agent" <<'EOF'
#!/usr/bin/env python3
import os, signal, sys
running = True
def stop(signum, frame):
    print("\nINTERRUPTED", flush=True)
signal.signal(signal.SIGINT, stop)
print("fake-agent> ", end="", flush=True)
for line in sys.stdin:
    line = line.rstrip("\n")
    if line == "/exit":
        print("bye", flush=True)
        break
    print("echo: " + line, flush=True)
    print("fake-agent> ", end="", flush=True)
EOF
chmod +x "$tmp/fake-agent"

mkdir -p "$tmp/state/agent.sh/sessions"
cat >"$tmp/state/agent.sh/sessions/saved-session.json" <<'EOF'
{"id":"saved-session","cwd":"/tmp","messages":[]}
EOF
cat >"$tmp/config.json" <<'EOF'
{"gateway":{"passcode":"test-passcode"}}
EOF
XDG_STATE_HOME="$tmp/state" python3 "$root/gateway.py" --agent "$tmp/fake-agent" --cwd "$tmp" \
  --config "$tmp/config.json" --port 0 >"$tmp/server.out" \
  2>"$tmp/server.err" &
gw=$!
for _ in $(seq 100); do
  if grep -q listening "$tmp/server.out"; then break; fi
  sleep .05
done
[[ -s "$tmp/server.out" ]] || { cat "$tmp/server.err" >&2; exit 1; }
port=$(sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' "$tmp/server.out")
[[ -n "$port" ]]

PORT="$port" python3 - "$tmp" <<'PY'
import json, os, sys, time, urllib.error, urllib.request
port=os.environ["PORT"]
base=f"http://127.0.0.1:{port}"
def get(path, opener=None):
    with ((opener.open if opener else urllib.request.urlopen)(base+path, timeout=3)) as r:
        return r.read()
def post(path, obj, opener=None):
    req=urllib.request.Request(base+path, data=json.dumps(obj).encode(), headers={"Content-Type":"application/json"}, method="POST")
    with ((opener.open if opener else urllib.request.urlopen)(req, timeout=3)) as r:
        return r.status
assert json.loads(get("/healthz"))["alive"]
page=get("/")
assert b"Unlock" in page
try: post("/auth", {"passcode":"wrong"}); raise AssertionError("wrong passcode")
except urllib.error.HTTPError as e: assert e.code == 401
jar=urllib.request.HTTPCookieProcessor(); opener=urllib.request.build_opener(jar)
assert post("/auth", {"passcode":"test-passcode"}, opener) == 204
page=get("/?session=work", opener)
assert b"agent.sh" in page
assert b"sessions-toggle" in page
first=get("/events?session=work&after=0", opener).decode()
sessions=json.loads(get("/sessions", opener))
assert any(item["id"] == "work" for item in sessions)
saved=next(item for item in sessions if item["id"] == "saved-session")
assert saved["messages"] == 0
assert saved["cwd"] == "/tmp"
assert b"slice(0,8)" in page
assert b"xterm@5.3.0" in page
assert b"new Terminal" in page
assert "fake-agent>" in first, first
assert post("/input?session=work", {"input":"hello\n"}, opener) == 204
for _ in range(30):
    event=get("/events?session=work&after=0", opener).decode()
    if "echo: hello" in event: break
    post("/input?session=work", {"input":"hello\n"}, opener)
    time.sleep(.05)
else: raise AssertionError(event)
assert post("/signal?session=work", {"signal":"INT"}, opener) == 204
try:
    req=urllib.request.Request(base+"/input", data=b"not-json", headers={"Content-Type":"application/json"}, method="POST")
    opener.open(req)
    raise AssertionError("invalid JSON accepted")
except urllib.error.HTTPError as e:
    assert e.code == 400
# A web page the user has open must not reach the agent: not with a
# cross-site request (Origin), not through a rebound DNS name (Host), and not
# with a form-style body that needs no CORS preflight.
import http.client
cookie=next(c for c in jar.cookiejar)
def raw(method, path, body=b"", **headers):
    c=http.client.HTTPConnection("127.0.0.1", int(port), timeout=3)
    h={"Cookie": cookie.name+"="+cookie.value}
    h.update({k.replace("_","-"): v for k, v in headers.items()})
    c.request(method, path, body=body, headers=h)
    r=c.getresponse(); r.read(); c.close()
    return r.status
body=json.dumps({"input":"x\n"}).encode()
assert raw("POST", "/input?session=work", body,
           Content_Type="application/json") == 204
assert raw("POST", "/input?session=work", body,
           Content_Type="application/json",
           Origin="https://evil.example") == 403
assert raw("POST", "/input?session=work", body,
           Content_Type="text/plain") == 415
assert raw("POST", "/input?session=work", body,
           Content_Type="application/json",
           Host="evil.example:"+port) == 403
assert raw("GET", "/events?session=work&after=0",
           Host="rebound.evil.example") == 403
assert raw("GET", "/ws?session=work", Origin="https://evil.example",
           Upgrade="websocket", Connection="Upgrade",
           Sec_WebSocket_Key="dGVzdA==", Sec_WebSocket_Version="13") == 403
assert raw("POST", "/input?session=work", body,
           Content_Type="application/json",
           Origin=f"http://127.0.0.1:{port}") == 204
print("PASS: gateway refuses other origins and hosts")
print("PASS: gateway HTTP PTY bridge")
PY

# Exercise the WebSocket endpoint with a minimal RFC 6455 client.
PORT="$port" python3 - <<'PY'
import base64, json, os, socket, struct, time
port=int(os.environ["PORT"])
a=socket.create_connection(("127.0.0.1", port), timeout=3)
a.sendall(b"POST /auth HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 28\r\n\r\n{\"passcode\":\"test-passcode\"}")
reply=a.recv(4096).decode(); a.close()
cookie=[line.split(': ',1)[1].split(';',1)[0] for line in reply.splitlines() if line.lower().startswith('set-cookie:')][0]
s=socket.create_connection(("127.0.0.1", port), timeout=3)
key=base64.b64encode(b"gateway-test-key").decode()
s.sendall(("GET /ws HTTP/1.1\r\nHost: localhost\r\nCookie: "+cookie+"\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: "+key+"\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
# The first frames can come in the same read as the handshake: keep them
pending=b''
while b"\r\n\r\n" not in pending: pending += s.recv(4096)
head, pending = pending.split(b"\r\n\r\n", 1)
assert b"101 Switching Protocols" in head
def exact(n):
    global pending
    data, pending = pending[:n], pending[n:]
    while len(data)<n: data += s.recv(n-len(data))
    return data
def frame(data):
    data=data.encode(); mask=b"test"; n=len(data)
    header=b"\x81"
    if n < 126: header += bytes([0x80|n])
    else: header += b"\xfe" + struct.pack('!H', n)
    return header+mask+bytes(x^mask[i%4] for i,x in enumerate(data))
def read_frame():
    h=exact(2); n=h[1]&127
    if n==126: n=struct.unpack('!H',exact(2))[0]
    elif n==127: n=struct.unpack('!Q',exact(8))[0]
    mask=exact(4) if h[1]&128 else None
    d=exact(n)
    if mask: d=bytes(x^mask[i%4] for i,x in enumerate(d))
    return json.loads(d)
seen=[]
s.settimeout(3)
for _ in range(2):
    seen.append(read_frame())
s.sendall(frame(json.dumps({'type':'input','data':'ws hello\n'})))
for _ in range(20):
    item=read_frame()
    seen.append(item)
    if item.get('type')=='output' and 'echo: ws hello' in item.get('data',''): break
else: raise AssertionError(seen)
s.sendall(frame(json.dumps({'type':'signal','signal':'INT'})))
s.close()
print("PASS: gateway WebSocket PTY bridge")
PY


# Without a passcode the gateway does not start: anything that reaches the
# port could drive the agent.
echo '{}' >"$tmp/empty.json"
if python3 "$root/gateway.py" --agent "$tmp/fake-agent" --cwd "$tmp" \
     --config "$tmp/empty.json" --port 0 >"$tmp/nopass.out" 2>&1; then
  echo "FAIL: the gateway started without a passcode" >&2; exit 1
fi
grep -q passcode "$tmp/nopass.out" ||
  { echo "FAIL: no word on the missing passcode" >&2; exit 1; }
echo "PASS: gateway needs a passcode"
