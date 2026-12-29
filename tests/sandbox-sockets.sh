#!/usr/bin/env bash
# Regression: in the sandbox, a command must not reach the user's unix
# sockets (ssh-agent here; the session bus, tmux and docker alike): Landlock
# does not govern connect(), so their variables are dropped and their
# directories hidden. Skipped where the sandbox or user namespaces are missing.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
command -v python3 >/dev/null 2>&1 || { echo "SKIP: no python3"; exit 0; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-sockets-test.XXXXXXXX")
srv=""
trap '[[ -z "$srv" ]] || kill "$srv" 2>/dev/null || true; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work" "$tmp/config" "$tmp/state" "$tmp/agent"
fail() {
  printf 'FAIL: %s\n' "$1" >&2; shift
  [[ $# -eq 0 ]] || cat "$@" >&2
  exit 1
}

# A fake provider: the first request gets $FIXTURE, later ones $FIXTURE_NEXT
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'curl 1.0'; exit; fi
while (( $# )); do
  if [[ "$1" == -D ]]; then printf 'HTTP/1.1 200 OK\r\n\r\n' >"$2"; shift 2
  else shift; fi
done
cat >/dev/null
n=0; [[ -f "$FIXTURE.count" ]] && n=$(<"$FIXTURE.count")
echo $((n + 1)) >"$FIXTURE.count"
if (( n > 0 )); then cat "$FIXTURE_NEXT"; else cat "$FIXTURE"; fi
CURL
chmod +x "$tmp/bin/curl"

# A stand-in for ssh-agent
sock="$tmp/agent/agent.sock"
python3 -I - "$sock" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(4)
while True:
    c, _ = s.accept(); c.sendall(b"agent"); c.close()
PY
srv=$!
for _ in $(seq 50); do [[ -S "$sock" ]] && break; sleep .1; done

cmd="python3 -I -c 'import socket; s = socket.socket(socket.AF_UNIX);
s.connect(\"$sock\"); print(\"REACHED\")' >out.txt 2>&1
echo \"sock=\${SSH_AUTH_SOCK-unset}\" >>out.txt"
jq -nc --arg c "$cmd" '
  {type:"response.output_item.added",
   item:{type:"function_call", id:"i1", call_id:"c1", name:"bash"}},
  {type:"response.output_item.done",
   item:{type:"function_call", id:"i1", call_id:"c1", name:"bash",
         arguments:({command:$c} | tojson)}},
  {type:"response.completed"}' | sed 's/^/data: /' >"$tmp/call.sse"
printf 'data: %s\ndata: {"type":"response.completed"}\n' \
  '{"type":"response.output_text.delta","delta":"done"}' >"$tmp/done.sse"

(cd "$tmp/work" && env PATH="$tmp/bin:$PATH" FIXTURE="$tmp/call.sse" \
    FIXTURE_NEXT="$tmp/done.sse" HOME="$tmp" \
    AGENT_CONFIG_DIR="$tmp/config" AGENT_SYSTEM_CONFIG="$tmp/no-config" \
    SESSION_DIR="$tmp/state/sessions" AGENT_HISTFILE="$tmp/state/history" \
    HTTP_CLIENT=curl PROVIDER=ollama SANDBOX=auto AUTO_COMPACT=0 \
    AGENT_PLUGINS=none SSH_AUTH_SOCK="$sock" \
    bash "$root/agent.sh" -y 'reach the agent' \
    >"$tmp/out" 2>"$tmp/err") ||
  fail "agent.sh exited with an error" "$tmp/err"
about=$(cat "$tmp/out" "$tmp/err" | tr -s ' \n' ' ')
if [[ "$about" != *"the user's sockets hidden"* ]]; then
  echo "SKIP: no sandbox or no user namespaces here"
  exit 0
fi
[[ -f "$tmp/work/out.txt" ]] || fail "the command did not run" "$tmp/err"
! grep -qx REACHED "$tmp/work/out.txt" ||
  fail "the command reached the ssh-agent socket" "$tmp/work/out.txt"
grep -qx 'sock=unset' "$tmp/work/out.txt" ||
  fail "SSH_AUTH_SOCK reached the command" "$tmp/work/out.txt"
printf 'PASS: sandboxed commands cannot reach the user sockets\n'
