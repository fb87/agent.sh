#!/usr/bin/env bash
# Regression: /session del and --clean-session remove only intended sessions.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-session-clean.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/sessions/backup" "$tmp/config" "$tmp/work"

# Cleanup includes backups, leaves recent files and unrelated names alone, and
# accepts only a positive number of complete days.
touch "$tmp/sessions/old.json" "$tmp/sessions/backup/old-backup.json"
touch "$tmp/sessions/new.json" "$tmp/sessions/backup/new-backup.json"
touch "$tmp/sessions/not a session.json"
touch -t 200001010000 "$tmp/sessions/old.json" \
  "$tmp/sessions/backup/old-backup.json" "$tmp/sessions/not a session.json"
out=$(SESSION_DIR="$tmp/sessions" bash "$root/agent.sh" --clean-session 2)
[[ "$out" == *'Removed 2 session(s) older than 2 days.'* ]]
[[ ! -e "$tmp/sessions/old.json" ]]
[[ ! -e "$tmp/sessions/backup/old-backup.json" ]]
[[ -e "$tmp/sessions/new.json" ]]
[[ -e "$tmp/sessions/backup/new-backup.json" ]]
[[ -e "$tmp/sessions/not a session.json" ]]
for bad in 0 nope; do
  if SESSION_DIR="$tmp/sessions" bash "$root/agent.sh" \
       --clean-session "$bad" >/dev/null 2>&1; then
    echo "FAIL: cleanup accepted '$bad'" >&2
    exit 1
  fi
done

session_json() {
  jq -nc --arg id "$1" --arg cwd "$tmp/work" \
    '{id:$id,cwd:$cwd,messages:[{role:"system",content:"test"}]}'
}
run_agent() {
  (cd "$tmp/work" && printf '%s\n' "$1" /exit | env \
    HOME="$tmp" SESSION_DIR="$tmp/sessions" AGENT_CONFIG_DIR="$tmp/config" \
    AGENT_SYSTEM_CONFIG="$tmp/no-config" AGENT_PLUGINS=none PROVIDER=ollama \
    SANDBOX=off bash "$root/agent.sh" "${@:2}")
}

# A unique prefix removes a session. An exact id removes duplicate main and
# backup copies so the reported session cannot still be resumed.
session_json delete-prefix-123 >"$tmp/sessions/delete-prefix-123.json"
run_agent '/session del delete-pre' >"$tmp/delete.out" 2>"$tmp/delete.err"
[[ ! -e "$tmp/sessions/delete-prefix-123.json" ]]
grep -q 'Deleted session delete-prefix-123' "$tmp/delete.out"
session_json duplicate-id >"$tmp/sessions/duplicate-id.json"
session_json duplicate-id >"$tmp/sessions/backup/duplicate-id.json"
run_agent '/session del duplicate-id' >"$tmp/duplicate.out" 2>"$tmp/duplicate.err"
[[ ! -e "$tmp/sessions/duplicate-id.json" ]]
[[ ! -e "$tmp/sessions/backup/duplicate-id.json" ]]

# Refuse to delete the active session: a later save must not recreate something
# the command claimed to have deleted.
session_json active-id >"$tmp/sessions/active-id.json"
run_agent '/session del active-id' -r active-id \
  >"$tmp/active.out" 2>"$tmp/active.err"
[[ -e "$tmp/sessions/active-id.json" ]]
grep -q 'Cannot delete the active session' "$tmp/active.err"

printf 'PASS: session cleanup and deletion\n'
