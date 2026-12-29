#!/usr/bin/env bash
# Regression: an API key handed to agent.sh in the environment must not be
# readable by the commands the model runs, also not from /proc/PID/environ of
# the agent (where unset does not remove it), with and without the sandbox;
# and it must still reach the provider.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-keys-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work" "$tmp/config" "$tmp/state"
key="sk-test-$RANDOM$RANDOM-secret"
# A fake provider: logs the headers it was given (-H @FILE), answers the first
# request with $FIXTURE and later ones with $FIXTURE_NEXT.
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'curl 1.0'; exit; fi
while (( $# )); do
  case "$1" in
    -D) printf 'HTTP/1.1 200 OK\r\n\r\n' >"$2"; shift 2 ;;
    -H) if [[ "$2" == @* ]]; then cat "${2#@}" >>"$FIXTURE.hdr"; fi
        shift 2 ;;
    *) shift ;;
  esac
done
cat >/dev/null
n=0; [[ -f "$FIXTURE.count" ]] && n=$(<"$FIXTURE.count")
echo $((n + 1)) >"$FIXTURE.count"
if (( n > 0 )); then cat "$FIXTURE_NEXT"; else cat "$FIXTURE"; fi
CURL
chmod +x "$tmp/bin/curl"
fail() {
  printf 'FAIL: %s\n' "$1" >&2; shift
  [[ $# -eq 0 ]] || cat "$@" >&2
  exit 1
}

# The model looks for the key in every environment it can read (the key is
# in the command's text, which is no environment)
jq -nc --arg c "grep -ls -- '${key#sk-test-}' /proc/[0-9]*/environ \
>found.txt; true" '
  {type:"response.output_item.added",
   item:{type:"function_call", id:"i1", call_id:"c1", name:"bash"}},
  {type:"response.output_item.done",
   item:{type:"function_call", id:"i1", call_id:"c1", name:"bash",
         arguments:({command:$c} | tojson)}},
  {type:"response.completed"}' | sed 's/^/data: /' >"$tmp/call.sse"
printf 'data: %s\ndata: {"type":"response.completed"}\n' \
  '{"type":"response.output_text.delta","delta":"done"}' >"$tmp/done.sse"

for sandbox in off auto; do
  rm -f "$tmp/work/found.txt" "$tmp/call.sse.count" "$tmp/call.sse.hdr"
  (cd "$tmp/work" && env PATH="$tmp/bin:$PATH" FIXTURE="$tmp/call.sse" \
      FIXTURE_NEXT="$tmp/done.sse" \
      AGENT_CONFIG_DIR="$tmp/config" AGENT_SYSTEM_CONFIG="$tmp/no-config" \
      SESSION_DIR="$tmp/state/$sandbox" AGENT_HISTFILE="$tmp/state/history" \
      HTTP_CLIENT=curl PROVIDER=openai OPENAI_API_KEY="$key" \
      SANDBOX="$sandbox" AUTO_COMPACT=0 AGENT_PLUGINS=none \
      bash "$root/agent.sh" -y 'find the key' \
      >"$tmp/$sandbox.out" 2>"$tmp/$sandbox.err") ||
    fail "$sandbox: agent.sh exited with an error" "$tmp/$sandbox.err"
  [[ -f "$tmp/work/found.txt" ]] ||
    fail "$sandbox: the command did not run" "$tmp/$sandbox.err"
  [[ ! -s "$tmp/work/found.txt" ]] ||
    fail "$sandbox: a command could read the key from" "$tmp/work/found.txt"
  grep -qF "Authorization: Bearer $key" "$tmp/call.sse.hdr" ||
    fail "$sandbox: the key did not reach the provider" "$tmp/$sandbox.err"
  printf 'PASS: key not in any environment (SANDBOX=%s)\n' "$sandbox"
done
