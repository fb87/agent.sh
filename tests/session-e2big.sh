#!/usr/bin/env bash
# Regression: large model replies must not enter child-process environments.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-e2big-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work" "$tmp/config" "$tmp/state"
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'curl 1.0'; exit; fi
while (( $# )); do
  if [[ "$1" == -D ]]; then
    printf 'HTTP/1.1 200 OK\r\n\r\n' >"$2"; shift 2
  else shift; fi
done
cat >/dev/null
cat "$FIXTURE"
CURL
chmod +x "$tmp/bin/curl"
# More than Linux's common 128 KiB per-environment-string limit, delivered in
# chunks just as a streaming provider would send it.
jq -nr 'range(0;4) | "data: " + ({type:"response.output_text.delta", delta:("x" * 40000)} | tojson) + "\n"' >"$tmp/sse"
printf 'data: {"type":"response.completed"}\n\n' >>"$tmp/sse"
run_agent() {
  local name="$1" plugin="$2"; shift 2
  local sessions="$tmp/state/$name"
  mkdir -p "$sessions"
  if ! (cd "$tmp/work" && env PATH="$tmp/bin:$PATH" FIXTURE="$tmp/sse" \
      AGENT_CONFIG_DIR="$tmp/config" AGENT_SYSTEM_CONFIG="$tmp/no-config" \
      SESSION_DIR="$sessions" AGENT_HISTFILE="$tmp/state/history" \
      PROVIDER=ollama SANDBOX=off AUTO_COMPACT=0 AGENT_PLUGINS="$plugin" \
      "$@" bash "$root/agent.sh" 'test large reply' >"$tmp/$name.out" 2>"$tmp/$name.err"); then
    printf 'FAIL: %s\n' "$name" >&2
    cat "$tmp/$name.err" >&2
    return 1
  fi
  local file
  for file in "$sessions"/*.json; do
    jq -e 'any(.messages[]; .role == "assistant" and (.content | length) == 160000)' "$file" >/dev/null
    printf 'PASS: %s\n' "$name"
    return 0
  done
  printf 'FAIL: %s: no session\n' "$name" >&2
  return 1
}
for name in MESSAGES out msg result; do
  run_agent "$name" none "$name=seed"
done
printf '%s\n' 'export MESSAGES' 'set -a' \
  'test_hook() { export MESSAGES; set -a; }' \
  'agent_hook turn_start test_hook' >"$tmp/config/test.sh"
run_agent plugin "$tmp/config/test.sh" body=seed msgs=seed
# Resuming a large history also must not re-export it after plugin loading.
if ! (cd "$tmp/work" && env PATH="$tmp/bin:$PATH" FIXTURE="$tmp/sse" \
    AGENT_CONFIG_DIR="$tmp/config" AGENT_SYSTEM_CONFIG="$tmp/no-config" \
    SESSION_DIR="$tmp/state/plugin" AGENT_HISTFILE="$tmp/state/history" \
    PROVIDER=ollama SANDBOX=off AUTO_COMPACT=0 AGENT_PLUGINS="$tmp/config/test.sh" \
    msgs=seed body=seed bash "$root/agent.sh" -c 'test resume' >"$tmp/resume.out" 2>"$tmp/resume.err"); then
  printf 'FAIL: resume\n' >&2; cat "$tmp/resume.err" >&2; exit 1
fi
jq -e '[.messages[] | select(.role == "assistant" and (.content | length) == 160000)] | length == 2' "$tmp/state/plugin/"*.json >/dev/null
printf 'PASS: resume\n'
