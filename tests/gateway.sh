#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-gateway-test.XXXXXXXX")
gw=""
cleanup() { [[ -n "${gw:-}" ]] && kill "$gw" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT

cat >"$tmp/fake-agent" <<'EOF'
#!/usr/bin/env python3
import os, signal, sys, time
running = True
def stop(signum, frame):
    print("\nINTERRUPTED", flush=True)
signal.signal(signal.SIGINT, stop)
print("args:", sys.argv[1:], flush=True)
print("fake-agent> ", end="", flush=True)
for line in sys.stdin:
    line = line.rstrip("\n")
    if line == "/exit":
        print("bye", flush=True)
        break
    if line == "split":
        for part in (b"\xc3", b"\xa9 split-done\n"):
            os.write(1, part); time.sleep(.3)
        continue
    if line == "big":
        for i in range(30000): print("%06d" % i + "x" * 90)
        print("big-done", flush=True)
        continue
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
assert json.loads(get("/healthz?session=probe"))["alive"]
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
assert not any(item["id"] == "probe" for item in sessions), "healthz started an agent"
assert "args: []" in first, first  # not a saved session: no -r
assert "'-r', 'saved-session'" in get("/events?session=saved-session", opener).decode()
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
def refused(path, headers, code, data=None):
    req=urllib.request.Request(base+path, data=data, headers=headers)
    try: opener.open(req, timeout=3)
    except urllib.error.HTTPError as e: assert e.code == code, (path, headers, e.code)
    else: raise AssertionError((path, headers))
evil={"Origin":"https://evil.example"}
refused("/ws", evil, 403)
refused("/input", {**evil,"Content-Type":"text/plain"}, 403, b'{"input":"x"}')
refused("/ws", {"Origin":"http://127.0.0.1:1"}, 403)
refused("/", {"Host":"evil.example:"+port}, 403)
refused("/events?session=a/b", {}, 400)
assert post("/auth", {"passcode":"test-passcode"}, opener) == 204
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
class Client:
    def __init__(self, session):
        self.s=socket.create_connection(("127.0.0.1", port), timeout=10)
        # A buffered reader: frames can arrive together with the handshake.
        self.f=self.s.makefile("rb")
        key=base64.b64encode(b"gateway-test-key").decode()
        self.s.sendall(f"GET /ws?session={session} HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost\r\nCookie: {cookie}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        assert b"101 Switching Protocols" in self.f.readline()
        while self.f.readline().strip(): pass
    def send(self, **message):
        data=json.dumps(message).encode(); mask=b"test"
        assert len(data) < 126
        self.s.sendall(b"\x81"+bytes([0x80|len(data)])+mask+bytes(x^mask[i%4] for i,x in enumerate(data)))
    def read(self):
        n=self.f.read(2)[1]
        if n==126: n=struct.unpack('!H',self.f.read(2))[0]
        elif n==127: n=struct.unpack('!Q',self.f.read(8))[0]
        return json.loads(self.f.read(n))
    def until(self, text):
        seen=""
        while text not in seen: seen += self.read().get("data","")
        return seen
c=Client("default")
c.until("fake-agent>")
c.send(type="input", data="ws hello\n"); c.until("echo: ws hello")
c.send(type="input", data="split\n"); assert "\u00e9 split-done" in c.until("split-done")
# More output than the 2 MB buffer: nothing repeated, and it keeps flowing.
c.send(type="input", data="big\n")
numbers=[int(x[:6]) for x in c.until("big-done").splitlines() if x[6:]=="x"*90]
assert numbers == sorted(set(numbers)) and numbers[-1] == 29999, len(numbers)
for i in range(5):
    c.send(type="input", data=f"after {i}\n"); c.until(f"echo: after {i}")
c.send(type="signal", signal="INT"); c.until("INTERRUPTED")
c.send(type="input", data="/exit\n")
while c.read() != {"type":"state","alive":False}: pass
c=Client("default"); assert "bye" not in c.until("fake-agent>")
print("PASS: gateway WebSocket PTY bridge")
PY

# Without a usable passcode it must not start; a non-ASCII one is usable.
for config in '{}' '{"gateway":{"passcode":1234}}' '{"gateway":{"passcode":"x"},}'; do
  printf '%s' "$config" >"$tmp/bad.json"
  rc=0
  timeout 5 python3 "$root/gateway.py" --agent "$tmp/fake-agent" --port 0 \
    --config "$tmp/bad.json" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 2 ]] || { echo "FAIL: started with $config ($rc)" >&2; exit 1; }
done
printf '%s' '{"gateway":{"passcode":"p\u00e4ss"}}' >"$tmp/uni.json"
(cd "$root" && PYTHONDONTWRITEBYTECODE=1 python3 -c '
import sys, gateway
auth = gateway.Auth(sys.argv[1])
assert auth.check("p\u00e4ss") and not auth.check("pass")' "$tmp/uni.json")
echo "PASS: gateway configuration"
