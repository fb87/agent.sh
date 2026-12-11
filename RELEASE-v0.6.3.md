# agent.sh v0.6.3

This release lets agent.sh speak HTTP through `xh` when you have it, and gives
the `/about` card a shape: it is grouped into sections and fits in 80 columns.
The E2BIG fix from the previous branch — long sessions and big files no longer
fail with "Argument list too long" when your shell exports a name agent.sh uses
internally — is in here too. Still one bash file; `jq` and `xh` or `curl`.

```sh
./agent.sh                     # REPL
HTTP_CLIENT=curl ./agent.sh    # insist on curl
./agent.sh "fix the tests"     # one-shot
```

## Highlights

- **One HTTP client, `xh` or `curl`.** Every request goes through one `http`
  function: `xh` where it is installed, `curl` otherwise. `HTTP_CLIENT=xh` or
  `HTTP_CLIENT=curl` insists on one; `/about` has an `http` line with the
  client in use and its version, and says when it fell back because `xh` was
  not found (`curl 8.x (xh not found)`) or because a setting forced it
  (`curl 8.x (HTTP_CLIENT=curl)`). Timeouts, the redirects the web tools
  follow and the `web_fetch` size limit behave the same on both.
- **Keys still never appear on a command line.** `curl` reads the header from
  a temporary file, and `xh` gets it in a private session file, so the key is
  not in `ps` either way.
- **A `/about` card you can read.** It is grouped into sections — model,
  session, workspace, tools, files, prompts, runtime — and fits in 80 columns:
  long values wrap under their column, paths break after a `/`, the home
  directory shows as `~`, each prompt gets its own line, and the runtime
  section lists the HTTP client, bash and jq separately.
- **The Nix package has `xh`.** `nix run github:fb87/agent.sh` and the dev
  shell put `xh` next to `bash`, `jq` and `curl` on `PATH`, so the Nix build
  uses `xh` and a plain checkout still works with `curl` alone.

## Fixed

- Long sessions and large files no longer fail with "Argument list too long"
  when the shell exports a variable whose name agent.sh also uses internally
  (`MESSAGES`, `out`, `content`, …), or when a plugin turns on `set -a`. Bash
  kept those names exported, so the history or the file being edited went into
  the environment of every program the agent started; editing a file over
  ~128 KiB failed this way. agent.sh now unexports inherited lower-case
  variables at startup (proxy settings such as `http_proxy` stay exported) and
  passes them on unchanged to the commands the model runs and to explorers.
  Other helpers it starts (`jq`, `curl`, plugins' commands) no longer see them.
- A session whose settings cannot be built is no longer fatal: a warning says
  it was not saved.
- The packaged Nix wrapper works with non-interactive bash, which does not
  provide the loadable `compgen -e` builtin used by interactive bash.

Everything from [v0.6.2](RELEASE-v0.6.2.md) is still there: the Landlock
sandbox for commands and the file tools, pasted and continued REPL input,
temporary sessions, one session per workspace, `/plan TEXT` and `/build TEXT`,
the Responses API only, the `todo` tool, plugins, the built-in providers and
GitHub Copilot sign-in, prompt commands, plan and build modes, `explore`
sub-agents, `AGENTS.md`, sessions and compaction, the Nix flake and module, and
JSON configuration. The [user manual](MANUAL.md) documents all of it.

## Upgrading

Nothing to change: no flag, setting or session format moved. Two things to
know:

- `xh` is optional. Without it everything works exactly as before through
  `curl`; with it installed, requests use it from now on unless
  `HTTP_CLIENT=curl` says otherwise.
- Nothing else needs a decision. The sandbox from 0.6.2 is untouched, and
  `/about` looks different but prints the same facts.

Check `/about`: the `runtime` section names the HTTP client in use, and the
`sandbox` line names the Landlock ABI or why it is off.

## Requirements

`bash`, `jq`, and `xh` or `curl` — one of the two, not both. If a client is
missing (`jq`, or `curl` when `xh` is not installed either), `need` looks in
the Nix store and offers to fetch it. The sandbox needs Linux 5.13 or later
(6.7 for `SANDBOX_NET=0`) and, once, a C compiler; without either, agent.sh
says so and runs commands unsandboxed. Web search works out of the box through
DuckDuckGo's HTML page; an API key or `SEARXNG_URL` makes it more reliable.

## Configuration

Settings come from built-in defaults, `/etc/agent.sh/config.json`,
`~/.config/agent.sh/config.json` and the environment, in that order.
Frequently used knobs:

| Variable | Default | Purpose |
| --- | --- | --- |
| `PROVIDER` | `opencode` | provider to use |
| `AGENT_API_KEY` | unset | API key; the provider's own `*_API_KEY` also works |
| `MODEL` | the provider's default | model to call |
| `URL` | the provider's endpoint | Responses API URL, ends in `/responses` |
| `REASONING` | the provider's default | reasoning effort (`""` = omit the field) |
| `THINKING` | unset | `on`/`off` (`""` = server default) |
| `TEMPERATURE` | unset | `0`..`2` (`""` = server default) |
| `AGENT_PLUGINS` | unset | plugin files and directories, colon-separated; `none` loads none |
| `CLI_HINTS` | `1` | `0` stops telling the model about the fast CLI tools |
| `AUTO` | `0` | `1` = run commands without asking |
| `MODE` | `build` | `plan` = read-only commands, no edits |
| `OUTSIDE` | `ask` | outside the workspace: `ask`, `allow`, `deny` |
| `ALLOW_PATHS` | unset | extra directories needing no question |
| `ASK_CMDS` | common system tools | programs that always need approval |
| `SANDBOX` | `auto` | `on` = refuse to run commands without it, `off` = none |
| `SANDBOX_NET` | `1` | `0` also removes network access (Linux 6.7+) |
| `SANDBOX_READ`, `SANDBOX_WRITE` | unset | extra paths commands may read or write |
| `MAX_OUT` | `20000` | tool output bytes sent back to the model |
| `READ_LINES` | `400` | lines the `read` tool returns at most |
| `WEB` | `1` | `0` removes `web_search` and `web_fetch` |
| `WEB_TIMEOUT` | `30` | seconds one web call may take |
| `HTTP_CLIENT` | `auto` | `xh` where installed, else `curl`; `xh` or `curl` forces one |
| `SEARXNG_URL` | unset | SearXNG server for `web_search` |
| `CONTEXT` | `0` | context window in tokens (`0` = unset) |
| `COMPACT_AT` | half of `CONTEXT`, else `100000` | history bytes that trigger compaction |
| `AUTO_COMPACT` | `1` | summarize a long history automatically |
| `TIMEOUT` | `300` | seconds of API silence before giving up |
| `CMD_TIMEOUT` | `600` | seconds one command may run (`0` = no cap) |
| `MAX_STEPS` | `0` | tool rounds per turn (`0` = no limit) |
| `SUBAGENTS` | `1` | `0` removes the `explore` tool |
| `SUB_MAX` | `4` | explorers running at the same time |
| `SESSION_DIR` | `~/.local/state/agent.sh/sessions` | where sessions live |
| `PROMPT_DIR` | unset | explicit prompt directory |

## Full changelog

See [CHANGELOG.md](CHANGELOG.md#063---2026-12-11).

## License

MIT — see [LICENSE](LICENSE).
