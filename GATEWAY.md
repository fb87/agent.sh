# Browser gateway

`gateway.py` runs `agent.sh` inside a pseudo-terminal (PTY) and exposes the
interactive session through a local browser. The browser uses a WebSocket for
bidirectional input and output, and xterm.js renders the VT100/ANSI terminal
escape sequences produced by the agent.

## Requirements

- Python 3
- A working `agent.sh` and its normal dependencies
- A browser with WebSocket support
- Internet access for the xterm.js assets loaded from jsDelivr

The gateway uses only Python's standard library. It does not modify
`agent.sh`.

## Start it

From the repository root:

```sh
python3 gateway.py \
  --agent "$PWD/agent.sh" \
  --cwd "$PWD" \
  --bind 127.0.0.1 \
  --port 8080 \
  --agent-arg=--new
```

Open a session URL such as <http://127.0.0.1:8080/?session=work> in a
browser. Each distinct session ID has its own independent agent PTY and output
buffer. An ID that is not a saved session starts a new one, and opening a session
whose agent has exited starts it again. When resuming a saved session, the gateway starts the agent in that
session's saved `cwd`, so relative file paths resolve correctly. Configure
authentication first by
adding `gateway.passcode` to `~/.config/agent.sh/config.json`:

```sh
install -d -m 700 ~/.config/agent.sh
python3 - <<'PY'
import json
from pathlib import Path
p = Path.home() / '.config/agent.sh/config.json'
data = json.loads(p.read_text()) if p.exists() else {}
data['gateway'] = {'passcode': 'change-this-passcode'}
p.write_text(json.dumps(data, indent=2) + '\n')
p.chmod(0o600)
PY
```

The `--agent-arg` option may be repeated to pass additional arguments to
`agent.sh`:

```sh
python3 gateway.py --agent-arg=--new --agent-arg=--plan
```

For a background process, redirect its output and retain its PID so it can be
stopped later:

```sh
nohup python3 gateway.py --agent "$PWD/agent.sh" --cwd "$PWD" \
  --bind 127.0.0.1 --port 8080 --agent-arg=--new \
  >gateway.log 2>&1 &
echo $! >gateway.pid
```

Stop that process with `kill "$(cat gateway.pid)"`. Do not kill unrelated
`agent.sh` processes.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `--agent PATH` | `./agent.sh` | Agent executable to run in the PTY |
| `--cwd PATH` | current directory | Working directory for the agent |
| `--bind ADDRESS` | `127.0.0.1` | Listen address; loopback only |
| `--port PORT` | `8080` | TCP port |
| `--agent-arg ARG` | none | Argument passed to the agent; repeatable |
| `--allow-host NAME` | none | Extra accepted host name, for a reverse proxy; repeatable |
| `--config PATH` | `~/.config/agent.sh/config.json` | Gateway configuration |

Non-loopback bind addresses are intentionally rejected. The gateway reads the
passcode from the `gateway.passcode` string in the JSON configuration. For
example:

```json
{"gateway": {"passcode": "your-passcode"}}
```

The gateway does not start without a passcode, or when the file is not valid
JSON. The browser presents a lock screen,
and successful login receives an HttpOnly, SameSite=Strict session cookie. Keep
the config file private (mode 600 is recommended); the passcode is never sent
back to the browser. `/healthz` remains public for process monitoring, while
the terminal, WebSocket, legacy events, input, and signal endpoints require
a session.

Requests are refused unless their `Host` is `localhost`, `127.0.0.1`, `::1` or a
name given with `--allow-host`, and their `Origin`, if any, matches it. This
keeps other web pages from reaching the gateway. A reverse proxy must pass the
original `Host` header, port included, and its name must be allowed.

## Endpoints

- `GET /?session=ID` serves the terminal web interface. The page itself is
  public so it can display the login screen. The session ID uses letters,
  numbers, `_`, and `-`; omitted means `default`.
- `POST /auth` accepts `{"passcode":"..."}` and creates a session.
- `GET /auth` checks the current session; `DELETE /auth` logs out.
- `GET /sessions` returns the authenticated list of saved sessions. Each entry
  includes the full `id`, `cwd`, message count, and active state; the panel
  displays a short ID, path, and message count.
- `GET /healthz` returns `{"alive": true}` while the gateway is running. It says
  nothing about individual agents and never starts one.
- `GET /ws` upgrades to the WebSocket terminal connection.
- `GET /events` is a legacy, one-batch SSE debugging endpoint.
- `POST /input` and `POST /signal` are legacy HTTP input endpoints.

WebSocket text messages from the browser are JSON objects:

```json
{"type":"input","data":"/about\n"}
{"type":"signal","signal":"INT"}
```

Output messages have the form `{"type":"output","data":"..."}`. State
messages have the form `{"type":"state","alive":true}`.

## Troubleshooting

Check that the process is listening:

```sh
curl --max-time 5 http://127.0.0.1:8080/healthz
ps -ef | grep '[p]ython3 gateway.py'
```

If the page says `connecting...` or `disconnected; retrying...`, inspect the
browser developer console and the WebSocket entry under Network. Hard-refresh
the page after changing the gateway. The page loads xterm.js and its fit addon
from jsDelivr, so those assets must be reachable by the browser.

Run the gateway integration test from the repository root:

```sh
timeout 30 bash tests/gateway.sh
```
