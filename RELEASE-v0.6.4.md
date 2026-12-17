# agent.sh v0.6.4

This release adds a local browser gateway, improves provider isolation and
adds session maintenance commands and expanded integration coverage.

## Highlights

- **Browser gateway.** `gateway.py` runs agent.sh in a PTY and exposes it
  through a local browser WebSocket connection. It supports passcode
  authentication, saved-session selection, health checks and loopback-only
  binding. See [GATEWAY.md](GATEWAY.md).
- **Provider isolation.** Provider-specific credentials and settings no longer
  leak across provider switches or inherited configuration layers. Ollama-only
  thinking settings warn and are ignored by other providers.
- **Session maintenance.** List and delete sessions from the REPL, and remove
  old sessions with `agent.sh --clean-session DAYS`.

## Tests

HTTP client coverage now includes provider credentials, thinking settings and
provider switching. Gateway PTY bridges and session cleanup have integration
tests.

## Upgrading

Existing configuration and session formats remain compatible. The gateway is
optional and binds to loopback addresses only. Configure a passcode before
using it; see [GATEWAY.md](GATEWAY.md).

## Requirements

The normal requirements remain `bash`, `jq`, and `xh` or `curl`. The optional
gateway requires Python 3 and a browser with WebSocket support.

## License

MIT — see [LICENSE](LICENSE).
