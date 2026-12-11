#!/usr/bin/env bash
# Regression: agent state (model replies, the history, a file being edited)
# must not enter child-process environments, even when a same-named variable
# is exported by the user's shell; the user's own variables must still reach
# the commands the model runs, with their original values.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-e2big-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work" "$tmp/config" "$tmp/state"
# A fake provider: the first request gets $FIXTURE, later ones $FIXTURE_NEXT
# (default: $FIXTURE again), so a tool call can be followed by a reply.
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo 'curl 1.0'; exit; fi
while (( $# )); do
  if [[ "$1" == -D ]]; then
    printf 'HTTP/1.1 200 OK\r\n\r\n' >"$2"; shift 2
  else shift; fi
done
cat >/dev/null
n=0; [[ -f "$FIXTURE.count" ]] && n=$(<"$FIXTURE.count")
echo $((n + 1)) >"$FIXTURE.count"
if (( n > 0 )) && [[ -n "${FIXTURE_NEXT:-}" ]]; then cat "$FIXTURE_NEXT"
else cat "$FIXTURE"; fi
CURL
chmod +x "$tmp/bin/curl"
fail() { printf 'FAIL: %s\n' "$1" >&2; shift; [[ $# -eq 0 ]] || cat "$@" >&2; exit 1; }

# More than Linux's common 128 KiB per-environment-string limit, delivered in
# chunks just as a streaming provider would send it.
jq -nr 'range(0;4) | "data: " + ({type:"response.output_text.delta", delta:("x" * 40000)} | tojson) + "\n"' >"$tmp/sse"
printf 'data: {"type":"response.completed"}\n\n' >>"$tmp/sse"
printf 'data: %s\ndata: {"type":"response.completed"}\n' \
  '{"type":"response.output_text.delta","delta":"done"}' >"$tmp/done.sse"
# call_sse NAME ARGS_JSON: a reply that is one call of tool NAME
call_sse() {
  jq -nc --arg n "$1" --argjson a "$2" '
    {type:"response.output_item.added",
     item:{type:"function_call", id:"i1", call_id:"c1", name:$n}},
    {type:"response.output_item.done",
     item:{type:"function_call", id:"i1", call_id:"c1", name:$n,
           arguments:($a | tojson)}},
    {type:"response.completed"}' | sed 's/^/data: /'
}

# agent NAME FIXTURE [VAR=value ...] -- AGENT_ARGS...: run agent.sh in
# $tmp/work, its sessions in $tmp/state/NAME.
agent() {
  local name="$1" fixture="$2"; shift 2
  local -a vars=()
  while [[ "$1" != -- ]]; do vars+=("$1"); shift; done; shift
  mkdir -p "$tmp/state/$name"
  rm -f "$fixture.count"
  (cd "$tmp/work" && env PATH="$tmp/bin:$PATH" FIXTURE="$fixture" \
      AGENT_CONFIG_DIR="$tmp/config" AGENT_SYSTEM_CONFIG="$tmp/no-config" \
      SESSION_DIR="$tmp/state/$name" AGENT_HISTFILE="$tmp/state/history" \
      HTTP_CLIENT=curl PROVIDER=ollama SANDBOX=off AUTO_COMPACT=0 \
      AGENT_PLUGINS=none \
      "${vars[@]}" bash "$root/agent.sh" "$@" \
      >"$tmp/$name.out" 2>"$tmp/$name.err") ||
    fail "$name: agent.sh exited with an error" "$tmp/$name.err"
  ! grep -q 'Argument list too long' "$tmp/$name.err" ||
    fail "$name: a child hit the exec limit" "$tmp/$name.err"
}

# saved_reply NAME COUNT: the session of NAME has COUNT 160000-byte replies
saved_reply() {
  local file
  for file in "$tmp/state/$1"/*.json; do
    [[ -f "$file" ]] || break
    jq -e --argjson c "$2" '[.messages[] | select(.role == "assistant"
        and (.content | length) == 160000)] | length == $c' "$file" \
      >/dev/null || fail "$1: the large reply is not in the session" "$file"
    printf 'PASS: %s\n' "$1"
    return 0
  done
  fail "$1: no session" "$tmp/$1.err"
}

# A large reply, with the names the agent uses for it exported by the user.
for name in MESSAGES out msg result; do
  agent "$name" "$tmp/sse" "$name=seed" -- 'test large reply'
  saved_reply "$name" 1
done

# Plugins that export the history or turn on allexport.
printf '%s\n' 'export MESSAGES' 'set -a' \
  'test_hook() { export MESSAGES; set -a; }' \
  'agent_hook turn_start test_hook' >"$tmp/config/test.sh"
agent plugin "$tmp/sse" AGENT_PLUGINS="$tmp/config/test.sh" body=seed \
  msgs=seed -- 'test large reply'
saved_reply plugin 1
# Resuming a large history also must not re-export it after plugin loading.
agent plugin "$tmp/sse" AGENT_PLUGINS="$tmp/config/test.sh" body=seed \
  msgs=seed -- -c 'test resume'
saved_reply plugin 2

# Editing a file larger than the limit: the edit tool holds the whole file in
# locals (content, old, new), all exported by the user here.
{ for i in $(seq 1 5000); do printf 'line %05d padding padding\n' "$i"; done
  echo NEEDLE; } >"$tmp/work/big.txt"
call_sse edit '{"path":"big.txt","old":"NEEDLE","new":"EDITED"}' >"$tmp/edit.sse"
agent edit "$tmp/edit.sse" FIXTURE_NEXT="$tmp/done.sse" content=seed \
  old=seed new=seed rest=seed -- -y 'edit big.txt'
grep -qx EDITED "$tmp/work/big.txt" || fail "edit: big.txt was not edited" \
  "$tmp/edit.err"
printf 'PASS: edit\n'

# The user's lower-case variables reach the commands the model runs with their
# own values, not with what the agent kept under those names.
call_sse bash '{"command":"env > env.txt"}' >"$tmp/env.sse"
agent env "$tmp/env.sse" FIXTURE_NEXT="$tmp/done.sse" out=seed \
  user_var='a b=c' http_proxy=http://proxy.invalid:1 -- -y 'show env'
grep -qx 'out=seed' "$tmp/work/env.txt" || fail "env: out is not the user's" \
  "$tmp/work/env.txt"
grep -qx 'user_var=a b=c' "$tmp/work/env.txt" ||
  fail "env: user_var did not reach the command" "$tmp/work/env.txt"
grep -qx 'http_proxy=http://proxy.invalid:1' "$tmp/work/env.txt" ||
  fail "env: http_proxy did not reach the command" "$tmp/work/env.txt"
printf 'PASS: env\n'
