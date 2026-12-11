#!/usr/bin/env bash
# The HTTP clients: agent.sh against a local server, once with xh and once
# with curl (each skipped when it is not installed). Checks what reaches the
# server (key, headers, body), a retry after HTTP 429, web_fetch through a
# redirect and its size limit, the model list and the client /about shows
# (in a card no wider than 80 columns).
# Needs python3 for the server.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
command -v python3 >/dev/null 2>&1 || { echo "SKIP: no python3"; exit 0; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-http-test.XXXXXXXX")
trap 'kill "$srv" 2>/dev/null || true; rm -rf "$tmp"' EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; shift; [[ $# -eq 0 ]] || cat "$@" >&2; exit 1; }

# The provider and the web pages. Each /v1/responses request is logged; what
# it answers depends on the last thing the user said.
cat >"$tmp/server.py" <<'PY'
import http.server, json, os, sys, threading
log = sys.argv[1]
seen = {}
lock = threading.Lock()
def sse(*events):
    return "".join("data: " + json.dumps(e) + "\n\n" for e in events)
def text(t):
    return sse({"type": "response.output_text.delta", "delta": t},
               {"type": "response.completed"})
def call(name, args):
    item = {"type": "function_call", "id": "i1", "call_id": "c1", "name": name}
    return sse({"type": "response.output_item.added", "item": item},
               {"type": "response.output_item.done",
                "item": dict(item, arguments=json.dumps(args))},
               {"type": "response.completed"})
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, code, body, ctype="application/json", extra=()):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        for k, v in extra: self.send_header(k, v)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        base = "http://%s:%d" % self.server.server_address
        if self.path == "/v1/models":
            if self.headers.get("Authorization") != "Bearer sk-test":
                return self.send(401, '{"error":{"message":"bad key"}}')
            self.send(200, '{"data":[{"id":"model-a"},{"id":"model-b"}]}')
        elif self.path == "/moved":
            self.send(302, "", "text/plain", [("Location", base + "/page")])
        elif self.path == "/page":
            self.send(200, "<html><body><p>Hello from the page</p></body></html>",
                      "text/html; charset=utf-8")
        elif self.path == "/big":
            self.send(200, b"x" * 6000000, "text/plain")
        else:
            self.send(404, "not found", "text/plain")
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.headers.get("Transfer-Encoding") == "chunked" and not body:
            body = b""
        req = json.loads(body)
        with lock:
            with open(log, "a") as f:
                f.write(json.dumps({"headers": dict(self.headers),
                                    "body": req}) + "\n")
        items = req.get("input", [])
        said = next((i for i in reversed(items) if i.get("role") == "user"), {})
        said = json.dumps(said.get("content", ""))
        done = any(i.get("type") == "function_call_output" for i in items)
        base = "http://%s:%d" % self.server.server_address
        if "RETRY" in said:
            with lock:
                seen[said] = seen.get(said, 0) + 1
                first = seen[said] == 1
            if first:
                return self.send(429, '{"error":{"message":"slow down"}}')
            return self.send(200, text("after retry"), "text/event-stream")
        if "FETCH" in said and not done:
            return self.send(200, call("web_fetch", {"url": base + "/moved"}),
                             "text/event-stream")
        if "HUGE" in said and not done:
            return self.send(200, call("web_fetch", {"url": base + "/big"}),
                             "text/event-stream")
        self.send(200, text("ok"), "text/event-stream")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$tmp/server.py" "$tmp/requests.log" "$tmp/port" 2>"$tmp/server.err" &
srv=$!
for _ in $(seq 100); do [[ -s "$tmp/port" ]] && break; sleep 0.1; done
[[ -s "$tmp/port" ]] || fail "the test server did not start"
base="http://127.0.0.1:$(<"$tmp/port")"

# agent CLIENT NAME AGENT_ARGS...: run agent.sh with that client; stdout and
# stderr in $tmp/CLIENT.NAME.{out,err}
agent() {
  local client="$1" name="$2"; shift 2
  mkdir -p "$tmp/$client/config" "$tmp/$client/state" "$tmp/$client/work"
  (cd "$tmp/$client/work" && env HTTP_CLIENT="$client" \
      AGENT_CONFIG_DIR="$tmp/$client/config" \
      AGENT_SYSTEM_CONFIG="$tmp/no-config" \
      SESSION_DIR="$tmp/$client/state/sessions" \
      AGENT_HISTFILE="$tmp/$client/state/history" \
      PROVIDER=openai OPENAI_API_KEY=sk-test MODEL=model-a \
      URL="$base/v1/responses" SANDBOX=off AUTO_COMPACT=0 AGENT_PLUGINS=none \
      bash "$root/agent.sh" "$@" \
      >"$tmp/$client.$name.out" 2>"$tmp/$client.$name.err") ||
    fail "$client $name: agent.sh exited with an error" "$tmp/$client.$name.err"
}
# last_request: the request the server logged last, as JSON
last_request() { tail -n 1 "$tmp/requests.log"; }

ran=0
for client in xh curl; do
  if ! command -v "$client" >/dev/null 2>&1; then
    printf 'SKIP: %s is not installed\n' "$client"; continue
  fi
  ran=1

  printf '/about\n' | agent "$client" about
  grep -Eq "^  http +$client [0-9]" "$tmp/$client.about.out" ||
    fail "$client: /about does not show the client" "$tmp/$client.about.out"
  ! awk 'length($0) > 80' "$tmp/$client.about.out" | grep -q . ||
    fail "$client: /about has lines over 80 columns" "$tmp/$client.about.out"
  printf 'PASS: %s /about\n' "$client"

  : >"$tmp/requests.log"
  agent "$client" chat 'say hello'
  last_request | jq -e '
      .headers.Authorization == "Bearer sk-test"
      and .headers.Accept == "text/event-stream"
      and .headers["Content-Type"] == "application/json"
      and .body.model == "model-a"
      and (.body.input | tostring | contains("say hello"))' >/dev/null ||
    fail "$client: the request is not what was sent" "$tmp/requests.log"
  grep -q '^ok' "$tmp/$client.chat.out" ||
    fail "$client: the streamed reply did not arrive" "$tmp/$client.chat.out"
  printf 'PASS: %s request and stream\n' "$client"

  agent "$client" retry "RETRY please ($client)"
  grep -q 'HTTP 429; retrying' "$tmp/$client.retry.err" ||
    fail "$client: HTTP 429 was not retried" "$tmp/$client.retry.err"
  grep -q 'after retry' "$tmp/$client.retry.out" ||
    fail "$client: no reply after the retry" "$tmp/$client.retry.out"
  printf 'PASS: %s retry after 429\n' "$client"

  agent "$client" fetch -y 'FETCH the page'
  last_request | grep -q 'Hello from the page' ||
    fail "$client: web_fetch did not follow the redirect to the page" \
      "$tmp/$client.fetch.err"
  printf 'PASS: %s web_fetch through a redirect\n' "$client"

  agent "$client" huge -y 'HUGE page'
  last_request | grep -q 'Error: could not fetch' ||
    fail "$client: web_fetch took a body over its limit" "$tmp/$client.huge.err"
  printf 'PASS: %s web_fetch size limit\n' "$client"

  printf '/model list\n' | agent "$client" models
  grep -q 'model-b' "$tmp/$client.models.out" "$tmp/$client.models.err" ||
    fail "$client: /model list did not list the models" "$tmp/$client.models.err"
  printf 'PASS: %s /model list\n' "$client"
done
(( ran )) || echo "SKIP: neither xh nor curl is installed"
