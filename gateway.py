#!/usr/bin/env python3
"""Small localhost PTY gateway for the interactive agent.sh REPL.

This intentionally exposes the terminal stream rather than inventing a second
agent protocol. It is for local use: do not bind it to a public interface.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import http.server
import json
import os
import pty
import hmac
import http.cookies
import secrets
import select
import signal
import socket
import struct
import threading
import time
import urllib.parse
from pathlib import Path

HTML = r'''<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>agent.sh</title>
<link rel="stylesheet"
      href="https://cdn.jsdelivr.net/npm/xterm@5.3.0/css/xterm.css">
<style>
*{box-sizing:border-box}
#login{width:min(28rem,90vw);margin:auto;padding:2rem;
background:#181818;border:1px solid #444;color:#ddd}
#login h1{margin-top:0;font-size:1.2rem}
#login form{display:flex;gap:.5rem}
#passcode{flex:1;background:#222;color:#fff;border:1px solid #666;
padding:.55rem;font:inherit}
#error{min-height:1.2rem;color:#f88;margin-top:.7rem}
.hidden{display:none!important}
html,body{width:100%;height:100%;margin:0;overflow:hidden;
background:#111;color:#ddd;font:14px monospace}
main{width:100%;height:100%;display:flex;flex-direction:column;overflow:hidden}
#terminal{flex:1 1 auto;min-width:0;min-height:0;overflow:hidden;padding:.6rem}
#terminal .xterm{width:100%;height:100%}
#terminal .xterm-viewport{overflow-y:auto!important}
#status{flex:0 0 auto;padding:.35rem .6rem;color:#aaa;border-top:1px solid #333}
#controls{flex:0 0 auto;display:flex;padding:.6rem;gap:.5rem;
border-top:1px solid #444}
#sessions{position:fixed;top:0;right:0;width:min(20rem,85vw);height:100%;
background:#181818;border-left:1px solid #555;padding:1rem;z-index:2;
box-shadow:-4px 0 12px #0008;overflow:auto}
#sessions h2{font-size:1rem;margin-top:0}
#session-list{display:flex;flex-direction:column;gap:.4rem}
.session{display:block;width:100%;text-align:left;cursor:pointer}
.session.current{border-color:#8cf;background:#25405a}
button{background:#333;color:#fff;border:1px solid #777;
padding:.5rem .8rem;font:inherit}
button:hover{background:#555}
</style>
<section id="login">
<h1>agent.sh gateway</h1>
<form id="login-form">
<input id="passcode" type="password" autocomplete="current-password"
  placeholder="Passcode" autofocus>
<button>Unlock</button>
</form>
<div id="error" role="alert"></div>
</section>
<main class="hidden"><div id="terminal"></div><div id="status">connecting...</div>
<div id="controls">
<button type="button" id="interrupt">Ctrl-C</button>
<button type="button" id="sessions-toggle">Sessions</button>
<button type="button" id="lock">Lock</button>
</div></main>
<aside id="sessions" class="hidden">
<h2>Sessions</h2>
<div id="session-list">Loading...</div>
</aside>
<script src="https://cdn.jsdelivr.net/npm/xterm@5.3.0/lib/xterm.js"></script>
<script src="https://cdn.jsdelivr.net/npm/xterm-addon-fit@0.8.0/lib/xterm-addon-fit.js"></script>
<script>
const login=document.querySelector('#login');
const loginForm=document.querySelector('#login-form');
const passcode=document.querySelector('#passcode');
const error=document.querySelector('#error');
const main=document.querySelector('main');
const sessionPanel=document.querySelector('#sessions');
const sessionList=document.querySelector('#session-list');
const sessionId=new URLSearchParams(location.search).get('session')||'default';
let terminal, ws, stopped=false;
async function unlock(code){
  const response=await fetch('/auth',{method:'POST',headers:{
    'Content-Type':'application/json'},body:JSON.stringify({passcode:code})});
  if(!response.ok)throw new Error('Invalid passcode');
  login.classList.add('hidden'); main.classList.remove('hidden');
  startTerminal();
}
loginForm.onsubmit=async event=>{
  event.preventDefault(); error.textContent='';
  try{await unlock(passcode.value);passcode.value=''}
  catch(exception){error.textContent=exception.message;passcode.select()}
};
async function checkSession(){
  const response=await fetch('/auth');
  if(response.ok){login.classList.add('hidden');main.classList.remove('hidden');startTerminal()}
}
async function loadSessions(){
  const response=await fetch('/sessions');
  if(!response.ok)return;
  const sessions=await response.json(); sessionList.textContent='';
  sessions.forEach(item=>{
    const button=document.createElement('button');
    button.className='session'+(item.id===sessionId?' current':'');
    const shortId=item.id.slice(0,8);
    button.textContent=shortId+'  '+(item.cwd||'')+'  ['+
      item.messages+' messages]'+(item.alive?'':' (exited)');
    button.title=item.id;
    button.onclick=()=>{location.href='/?session='+encodeURIComponent(item.id)};
    sessionList.appendChild(button);
  });
  if(!sessions.length)sessionList.textContent='No sessions';
}
function startTerminal(){
  if(terminal)return;
  const status=document.querySelector('#status');
  terminal=new Terminal({convertEol:false,scrollback:10000,
    theme:{background:'#111'}});
  const fitAddon=new FitAddon.FitAddon(); terminal.loadAddon(fitAddon);
  const element=document.querySelector('#terminal'); terminal.open(element);
  function fit(){try{fitAddon.fit()}catch(exception){}}
  fit(); new ResizeObserver(fit).observe(element);
  window.addEventListener('resize',fit); terminal.focus();
  function connect(){
    const scheme=location.protocol==='https:'?'wss://':'ws://';
    ws=new WebSocket(scheme+location.host+'/ws'+location.search);
    ws.onopen=()=>{status.textContent='connected';terminal.focus()};
    ws.onmessage=event=>{
      const message=JSON.parse(event.data);
      if(message.type==='output')terminal.write(message.data);
      if(message.type==='state'){
        status.textContent=message.alive?'agent running':'agent exited';
        if(!message.alive)stopped=true;
      }
    };
    ws.onclose=()=>{if(!stopped){status.textContent='disconnected; retrying...';
      setTimeout(connect,1000)}};
    ws.onerror=()=>status.textContent='connection error';
  }
  terminal.onData(data=>{if(!stopped&&ws&&ws.readyState===WebSocket.OPEN)
    ws.send(JSON.stringify({type:'input',data}))});
  document.querySelector('#interrupt').onclick=()=>{
    if(ws&&ws.readyState===1)ws.send(JSON.stringify({type:'signal',signal:'INT'}));
    terminal.focus();
  };
  document.querySelector('#lock').onclick=async()=>{
    await fetch('/auth',{method:'DELETE'}); location.reload();
  };
  document.querySelector('#sessions-toggle').onclick=()=>{
    sessionPanel.classList.toggle('hidden'); loadSessions();
  };
  connect(); loadSessions();
}
checkSession();
</script>'''

class State:
    def __init__(self, master: int, pid: int, limit: int = 2_000_000):
        self.master, self.pid, self.limit = master, pid, limit
        self.lock = threading.RLock()
        self.changed = threading.Condition(self.lock)
        self.data = bytearray()
        self.chunks = []
        self.seq = 0
        self.alive = True
        self.exit_status = None

    def append(self, chunk: bytes) -> None:
        with self.changed:
            self.data.extend(chunk)
            if len(self.data) > self.limit:
                del self.data[:-self.limit]
            self.chunks.append(chunk)
            while sum(map(len, self.chunks)) > self.limit:
                self.chunks.pop(0)
            self.seq += 1
            self.changed.notify_all()

    def snapshot(self, after: int):
        with self.lock:
            if after <= 0:
                return self.seq, bytes(self.data), self.alive
            # Sequence numbers identify chunks, not bytes. The browser normally
            # receives the whole current buffer on its first connection; later
            # reconnects get the tail. This is intentionally simple.
            return self.seq, bytes(self.data), self.alive


def reader(state: State) -> None:
    try:
        while True:
            chunk = os.read(state.master, 65536)
            if not chunk:
                break
            state.append(chunk)
    except OSError:
        pass
    finally:
        with state.changed:
            state.alive = False
            state.changed.notify_all()


def ws_frame(payload: bytes, opcode: int = 1) -> bytes:
    first = 0x80 | (opcode & 0x0f)
    length = len(payload)
    if length < 126:
        return bytes([first, length]) + payload
    if length < 65536:
        return bytes([first, 126]) + struct.pack('!H', length) + payload
    return bytes([first, 127]) + struct.pack('!Q', length) + payload


def recv_exact(sock, size):
    parts = []
    while size:
        part = sock.recv(size)
        if not part:
            return None
        parts.append(part)
        size -= len(part)
    return b''.join(parts)


def ws_read(sock):
    head = recv_exact(sock, 2)
    if head is None:
        return None, None
    first, second = head
    opcode = first & 0x0f
    masked = second & 0x80
    length = second & 0x7f
    if length == 126:
        raw = recv_exact(sock, 2)
        if raw is None: return None, None
        length = struct.unpack('!H', raw)[0]
    elif length == 127:
        raw = recv_exact(sock, 8)
        if raw is None: return None, None
        length = struct.unpack('!Q', raw)[0]
    if length > 65536 or not masked:
        return None, None
    mask = recv_exact(sock, 4)
    data = recv_exact(sock, length)
    if mask is None or data is None:
        return None, None
    return opcode, bytes(value ^ mask[i % 4] for i, value in enumerate(data))


class Auth:
    def __init__(self, path=None):
        self.path = config_path = path or os.environ.get(
            "AGENT_CONFIG", os.path.join(
                os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config")),
                "agent.sh", "config.json"
            )
        )
        self.passcode = ""
        try:
            with open(config_path, encoding="utf-8") as config_file:
                gateway = json.load(config_file).get("gateway", {})
            value = gateway.get("passcode", "")
            if isinstance(value, str):
                self.passcode = value
        except (OSError, ValueError, AttributeError):
            pass
        self.sessions = set()
        self.lock = threading.RLock()

    @property
    def enabled(self):
        return bool(self.passcode)

    def check(self, code):
        return self.enabled and isinstance(code, str) and hmac.compare_digest(
            code, self.passcode
        )

    def create(self):
        token = secrets.token_urlsafe(32)
        with self.lock:
            self.sessions.add(token)
        return token

    def valid(self, token):
        with self.lock:
            return bool(token) and token in self.sessions

    def remove(self, token):
        with self.lock:
            self.sessions.discard(token)


# The names a request may use for this server. Any other Host is a page that
# had its own name resolve to 127.0.0.1 (DNS rebinding) to read the terminal.
LOOPBACK_NAMES = ("127.0.0.1", "localhost", "::1")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "agent-gateway/0.2"

    def log_message(self, fmt, *args):
        return

    @property
    def state(self) -> State:
        session_id = self.server.session_id(self)  # type: ignore[attr-defined]
        return self.server.get_state(session_id)  # type: ignore[attr-defined]

    @property
    def auth(self) -> Auth:
        return self.server.auth  # type: ignore[attr-defined]

    def session(self):
        cookies = http.cookies.SimpleCookie(self.headers.get("Cookie", ""))
        token = cookies.get("agent_gateway_session")
        return token and token.value if token else None

    def authenticated(self):
        return self.auth.enabled and self.auth.valid(self.session())

    def same_origin(self):
        """True if the request names this server and, when a browser sent it,
        comes from one of this server's own pages. A website the user has
        open must not reach the agent: a browser sends Origin with every
        cross-site POST and WebSocket, and a rebound DNS name shows in Host.
        """
        host = self.headers.get("Host", "")
        try:
            name = urllib.parse.urlsplit("//" + host).hostname or ""
        except ValueError:
            return False
        if name not in LOOPBACK_NAMES:
            return False
        origin = self.headers.get("Origin")
        if origin is None:      # not a browser: curl, xh, a script
            return True
        return origin == "http://" + host

    def refuse_foreign(self):
        """Answers 403 and returns True if same_origin() fails."""
        if self.same_origin():
            return False
        self.send_bytes(403, "forbidden: not from this gateway's page\n")
        return True

    def send_bytes(
        self, code, body, content_type="text/plain; charset=utf-8"
    ):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def read_json(self):
        # A web page can POST text/plain anywhere without asking first; it
        # cannot send application/json to another site without a CORS
        # preflight, which this server never grants.
        ctype = self.headers.get("Content-Type", "")
        if ctype.split(";", 1)[0].strip().lower() != "application/json":
            self.send_bytes(415, "Content-Type must be application/json\n")
            return None
        try:
            length = int(self.headers.get("Content-Length", "-1"))
        except ValueError:
            length = -1
        if length < 0 or length > 65536:
            self.send_bytes(413, "request body too large\n")
            return None
        try:
            value = json.loads(self.rfile.read(length))
        except (json.JSONDecodeError, UnicodeDecodeError):
            self.send_bytes(400, "invalid JSON\n")
            return None
        if not isinstance(value, dict):
            self.send_bytes(400, "JSON object required\n")
            return None
        return value

    def websocket(self):
        if not self.authenticated():
            self.send_bytes(401, "authentication required\n")
            return
        key = self.headers.get('Sec-WebSocket-Key', '')
        if self.headers.get('Upgrade', '').lower() != 'websocket' or not key:
            self.send_bytes(400, 'websocket upgrade required\n')
            return
        accept = base64.b64encode(hashlib.sha1(
            (key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()
        ).digest()).decode()
        self.send_response(101, 'Switching Protocols')
        self.send_header('Upgrade', 'websocket')
        self.send_header('Connection', 'Upgrade')
        self.send_header('Sec-WebSocket-Accept', accept)
        self.end_headers()
        sock = self.connection
        sock.settimeout(0.5)
        with self.state.lock:
            # Under the same lock as the snapshot: output that arrives while
            # the first frames go out is sent after them, not lost.
            initial = bytes(self.state.data)
            alive = self.state.alive
            chunk_index = len(self.state.chunks)
        try:
            if initial:
                output = {
                    'type': 'output',
                    'data': initial.decode('utf-8', 'replace'),
                }
                sock.sendall(ws_frame(json.dumps(output).encode()))
            state = {'type': 'state', 'alive': alive}
            sock.sendall(ws_frame(json.dumps(state).encode()))
            while alive:
                with self.state.changed:
                    if (
                        self.state.alive
                        and len(self.state.chunks) == chunk_index
                    ):
                        self.state.changed.wait(timeout=0.1)
                    # The bounded buffer may evict old chunks; in that case
                    # resending the current tail is preferable to losing data.
                    if chunk_index > len(self.state.chunks):
                        chunk_index = 0
                    pending = self.state.chunks[chunk_index:]
                    chunk_index = len(self.state.chunks)
                    alive = self.state.alive
                for data in pending:
                    output = {
                        'type': 'output',
                        'data': data.decode('utf-8', 'replace'),
                    }
                    sock.sendall(ws_frame(json.dumps(output).encode()))
                if not alive:
                    state = {'type': 'state', 'alive': False}
                    sock.sendall(ws_frame(json.dumps(state).encode()))
                    break
                # Do not block on a client frame while waiting for PTY output.
                # Browsers may connect before the agent produces its prompt.
                readable, _, _ = select.select([sock], [], [], 0)
                if not readable:
                    continue
                try:
                    opcode, payload = ws_read(sock)
                except socket.timeout:
                    continue
                if opcode is None:
                    break
                if opcode == 8:
                    break
                if opcode == 9:
                    sock.sendall(ws_frame(payload, 10))
                elif opcode == 1:
                    try:
                        obj = json.loads(payload.decode('utf-8'))
                    except (ValueError, UnicodeDecodeError):
                        error = {'type': 'error', 'error': 'invalid JSON'}
                        sock.sendall(ws_frame(json.dumps(error).encode()))
                        continue
                    if (
                        obj.get('type') == 'input'
                        and isinstance(obj.get('data'), str)
                    ):
                        if len(obj['data'].encode()) <= 65536:
                            with self.state.lock:
                                os.write(
                                    self.state.master, obj['data'].encode()
                                )
                    elif (
                        obj.get('type') == 'signal'
                        and obj.get('signal') == 'INT'
                    ):
                        try:
                            os.killpg(
                                os.getpgid(self.state.pid), signal.SIGINT
                            )
                        except OSError:
                            pass
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            self.close_connection = True

    def do_GET(self):
        if self.refuse_foreign():
            return
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/auth":
            status = 200 if self.authenticated() else 401
            return self.send_bytes(status, b"ok\n" if status == 200 else b"locked\n")
        if parsed.path == "/sessions":
            if not self.authenticated():
                return self.send_bytes(401, "authentication required\n")
            sessions = self.server.saved_sessions()
            return self.send_bytes(200, json.dumps(sessions), "application/json")
        if parsed.path == "/ws":
            return self.websocket()
        if parsed.path == "/":
            # The page contains the login form; terminal data remains protected.
            return self.send_bytes(200, HTML, "text/html; charset=utf-8")
        if parsed.path == "/healthz":
            body = json.dumps({"alive": self.state.alive}) + "\n"
            return self.send_bytes(200, body, "application/json")
        if parsed.path != "/events":
            return self.send_bytes(404, "not found\n")
        if not self.authenticated():
            return self.send_bytes(401, "authentication required\n")
        try:
            after = int(
                urllib.parse.parse_qs(parsed.query).get("after", ["0"])[0]
            )
        except ValueError:
            return self.send_bytes(400, "invalid after\n")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        # This endpoint returns one bounded batch per request. Closing the
        # response lets simple clients (curl, xh, urllib) finish without
        # needing a full streaming parser; browsers reconnect after each batch.
        self.close_connection = True
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            with self.state.changed:
                if self.state.alive and self.state.seq == after:
                    self.state.changed.wait(timeout=25)
                seq, data, alive = self.state.snapshot(after)
            event = {"seq": seq, "data": data.decode("utf-8", "replace")}
            self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
            state = json.dumps({"alive": alive}).encode()
            self.wfile.write(b"event: state\ndata: " + state + b"\n\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_DELETE(self):
        if self.refuse_foreign():
            return
        if self.path == "/auth":
            self.auth.remove(self.session())
            self.send_response(204)
            self.send_header(
                "Set-Cookie",
                "agent_gateway_session=; Max-Age=0; Path=/",
            )
            self.end_headers()
            return
        self.send_bytes(404, "not found\n")

    def do_POST(self):
        if self.refuse_foreign():
            return
        path = urllib.parse.urlparse(self.path).path
        if path == "/auth":
            obj = self.read_json()
            if obj is None:
                return
            if not self.auth.check(obj.get("passcode")):
                return self.send_bytes(401, "invalid passcode\n")
            token = self.auth.create()
            self.send_response(204)
            self.send_header(
                "Set-Cookie",
                "agent_gateway_session=" + token
                + "; HttpOnly; SameSite=Strict; Path=/",
            )
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        if path == "/input":
            if not self.authenticated():
                return self.send_bytes(401, "authentication required\n")
            obj = self.read_json()
            if obj is None:
                return
            text = obj.get("input")
            if (
                not isinstance(text, str)
                or not text
                or len(text.encode()) > 65536
            ):
                message = "input must be a non-empty string up to 64 KiB\n"
                return self.send_bytes(400, message)
            if not self.state.alive:
                return self.send_bytes(409, "agent has exited\n")
            try:
                with self.state.lock:
                    os.write(self.state.master, text.encode())
            except OSError:
                return self.send_bytes(409, "agent is unavailable\n")
            return self.send_bytes(204, b"")
        if path == "/signal":
            if not self.authenticated():
                return self.send_bytes(401, "authentication required\n")
            obj = self.read_json()
            if obj is None:
                return
            if obj.get("signal") != "INT":
                return self.send_bytes(400, 'only signal "INT" is supported\n')
            try:
                os.killpg(os.getpgid(self.state.pid), signal.SIGINT)
            except OSError:
                pass
            return self.send_bytes(204, b"")
        self.send_bytes(404, "not found\n")


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, handler, args):
        super().__init__(address, handler)
        self.args = args
        self.auth = Auth(args.config)
        self.states = {}
        self.states_lock = threading.RLock()

    def session_id(self, request):
        query = urllib.parse.urlparse(request.path).query
        value = urllib.parse.parse_qs(query).get("session", ["default"])[0]
        if not value or len(value) > 80 or any(
            char not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
            for char in value
        ):
            raise ValueError("invalid session")
        return value

    def session_files(self):
        root = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
        root = root / "agent.sh" / "sessions"
        return sorted(
            list(root.glob("*.json")) + list((root / "backup").glob("*.json")),
            key=lambda item: item.stat().st_mtime,
            reverse=True,
        )

    def session_info(self, session_id):
        for path in self.session_files():
            try:
                with path.open(encoding="utf-8") as session_file:
                    value = json.load(session_file)
                if value.get("id") == session_id:
                    return value
            except (OSError, ValueError, AttributeError):
                continue
        return None

    def saved_sessions(self):
        result = []
        for path in self.session_files():
            try:
                with path.open(encoding="utf-8") as session_file:
                    value = json.load(session_file)
                if isinstance(value.get("id"), str):
                    result.append({
                        "id": value["id"],
                        "cwd": value.get("cwd", ""),
                        "messages": len(value.get("messages", [])),
                        "alive": value["id"] in self.states,
                    })
            except (OSError, ValueError, AttributeError):
                continue
        known = {item["id"] for item in result}
        with self.states_lock:
            for session_id, state in self.states.items():
                if session_id not in known:
                    result.append({
                        "id": session_id, "cwd": str(self.args.cwd),
                        "messages": 0, "alive": state.alive,
                    })
        return result

    def get_state(self, session_id):
        with self.states_lock:
            state = self.states.get(session_id)
            if state is not None:
                return state
            pid, master = pty.fork()
            if pid == 0:
                session = self.session_info(session_id) or {}
                cwd = session.get("cwd") or self.args.cwd
                try:
                    os.chdir(cwd)
                except OSError:
                    os.chdir(self.args.cwd)
                os.environ.setdefault("TERM", "xterm-256color")
                command = [self.args.agent, *self.args.agent_arg]
                if session_id != "default":
                    command = [arg for arg in command if arg != "--new"]
                    command += ["-r", session_id]
                os.execv(self.args.agent, command)
            state = State(master, pid)
            self.states[session_id] = state
            threading.Thread(
                target=reader, args=(state,), daemon=True
            ).start()
            return state

    def stop_states(self):
        with self.states_lock:
            states = list(self.states.values())
        for state in states:
            try:
                os.killpg(os.getpgid(state.pid), signal.SIGTERM)
            except OSError:
                pass
        for state in states:
            try:
                os.close(state.master)
            except OSError:
                pass
            try:
                os.waitpid(state.pid, 0)
            except ChildProcessError:
                pass


def main():
    parser = argparse.ArgumentParser(
        description="serve an interactive agent.sh over a local PTY"
    )
    parser.add_argument(
        "--agent", default=str(Path(__file__).with_name("agent.sh"))
    )
    parser.add_argument("--cwd", default=os.getcwd())
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument(
        "--agent-arg", action="append", default=[],
        help="argument passed to agent.sh; may be repeated",
    )
    parser.add_argument(
        "--config", default=None,
        help="config.json containing gateway.passcode",
    )
    args = parser.parse_args()
    if args.bind not in ("127.0.0.1", "::1", "localhost"):
        parser.error(
            "refusing non-loopback bind; use a local reverse proxy explicitly"
        )
    server = Server((args.bind, args.port), Handler, args)
    if not server.auth.enabled:
        server.server_close()
        parser.error(
            "no gateway.passcode in " + server.auth.path + ": without one,"
            " any process or web page that reaches the port could drive the"
            " agent; set one first (see GATEWAY.md)"
        )
    address = f"http://{args.bind}:{server.server_address[1]}"
    print(f"agent gateway listening on {address}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.shutdown()
        server.stop_states()


if __name__ == "__main__":
    main()
