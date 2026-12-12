# Deploying CyDo

See the Running section of the [README](../README.md) for installation. This guide covers runtime tools, remote access, and running CyDo as a service.

## Runtime tools

Make the runtime tools for the features you use available on the server's `PATH`.

- `bwrap` (Bubblewrap) for sandboxed agents. On Ubuntu 24.04 and later, use the distro's system `bwrap`
  with an active AppArmor profile that permits unprivileged user namespaces.
- `git` for Git operations.
- `claude`, `codex`, or `copilot` for the corresponding agent.
- `heif-dec` and `jpegtran` for optional [HEIC conversion](#heic-attachments).

Without a tool, the feature that needs it is unavailable.

## Server environment

CyDo reads the listener, TLS, authentication and content-host variables at
startup, then removes them from its environment before any child process starts.
Agent executable overrides remain in the environment and are resolved when
CyDo prepares an agent launch. For a systemd user service, set the variables in
a [drop-in](#running-as-a-systemd-user-service).

- `CYDO_LISTEN_ADDRESS` is the TCP hostname or address. It defaults to
  `localhost`. Use `*` to listen on all interfaces, or on all IPv4 interfaces
  when the port is `0`. With authentication disabled, the only accepted TCP
  addresses are `localhost`, `127.0.0.1` and `::1`.
  For the login link, `cydo open` uses this address, substitutes `localhost`
  for `*`, and encloses IPv6 addresses in brackets.
- `CYDO_LISTEN_PORT` defaults to `3940`. Use a decimal integer from 0 to 65535.
  Invalid values prevent startup. Use `0` to let the system choose a free port
  on IPv4. An IPv6 listener requires an explicit nonzero port. CyDo logs the
  port it binds.
- `CYDO_LISTEN_SOCKET` sets a Unix socket path for a reverse proxy and overrides
  the TCP address and port. Relative paths resolve against the working
  directory. CyDo deletes any existing file at the path before binding.
  The TCP loopback restriction for disabled authentication does not apply to
  Unix sockets. In this mode, `cydo open` cannot produce a login link.
- `CYDO_TLS_CERT` and `CYDO_TLS_KEY` are paths to the PEM certificate chain
  and private key. Setting either enables HTTPS, so set both and use the full
  certificate chain. Restart CyDo to load renewed certificates.
- When `CYDO_AUTH` is unset, CyDo requires sign-in. Set a password with
  `cydo passwd` or sign in locally with `cydo open`. The only accepted value
  is `disabled`. An empty value or any other value prevents startup. Disabled
  authentication restricts TCP to the loopback addresses listed above, rejects
  `CYDO_CONTENT_HOST`, and shows a persistent warning in the UI.
- `CYDO_CONTENT_HOST` sets a separate hostname for agent-written HTML and SVG
  and requires authentication. Use a lowercase DNS name with no port. CyDo
  rejects invalid names at startup. Browsers that access CyDo at `localhost` or
  `127.0.0.1` always use `cydo-content.localhost`. Browsers that access CyDo
  at an IPv6 literal have no content host. CyDo serves previews on the same
  port as the request. Without a content host, remote browsers show HTML and
  SVG as source.
- `CYDO_CLAUDE_BIN`, `CYDO_CODEX_BIN`, `CYDO_COPILOT_BIN`, `CYDO_PI_BIN`
  and `CYDO_AGY_BIN` select the agent executables. They default to `claude`,
  `codex`, `copilot`, `pi` and `agy`, respectively. CyDo looks first in
  the prepared launch environment, where an agent can set overrides in
  `sandbox.env`, then in its own process environment. Use an absolute path
  (CyDo expands `~`) or a name to look up on the agent's effective `PATH`.
  An empty `CYDO_AGY_BIN` selects the default.

`CYDO_AUTH_USER` and `CYDO_AUTH_PASS` have been removed. Setting either one,
even to an empty value, prevents startup. Use `cydo passwd` instead.

## HTML and SVG previews

CyDo renders agent-written HTML and SVG from a separate hostname that never
receives CyDo's cookies. On `localhost`, previews work without setup.

For remote access, create a DNS name such as `cydo-content.example.net`. Prefer a
separate registrable domain. A same-site subdomain also works with CyDo's
host-only cookies. Forward both hostnames to the same backend, preserving each
original `Host` header. Make sure your TLS certificates cover both names.
Start CyDo with [`CYDO_CONTENT_HOST`](#server-environment) set to
`cydo-content.example.net`. Without a configured content host, remote HTML
and SVG are available as source.

## Running as a systemd user service

The flake's `service` package is a systemd user unit for the build it is in,
together with the `cydo` CLI. Build it to an out-link, which keeps it from
being garbage-collected, and link the unit through it once:

```bash
mkdir -p ~/.local/state ~/.config/systemd/user/default.target.wants
nix build -o ~/.local/state/cydo-unit .#service
ln -s ~/.local/state/cydo-unit/cydo.service ~/.config/systemd/user/
ln -s ../cydo.service ~/.config/systemd/user/default.target.wants/
systemctl --user daemon-reload && systemctl --user start cydo
```

`systemctl enable` would link the store file itself, which the next build
leaves behind. To update, run the `nix build` line again, then
`systemctl --user daemon-reload && systemctl --user restart cydo`.
Use `~/.local/state/cydo-unit/bin/cydo` for CLI commands such as
`cydo passwd`.

Set [server environment variables](#server-environment) in a drop-in, `~/.config/systemd/user/cydo.service.d/local.conf`:

```ini
[Service]
Environment=CYDO_LISTEN_ADDRESS=*
Environment=CYDO_TLS_CERT=/path/to/fullchain.pem CYDO_TLS_KEY=/path/to/key.pem
```

Uncaught errors are logged with a stack trace. Read the log with
`journalctl --user -u cydo`. As a user service, CyDo can apply per-agent memory limits.
See `sandbox.memory` and `total_agent_memory` in the config.yaml template
for the settings and their systemd requirements.

## Restarts and shutdown

Start CyDo with `cydo server --no-resume-tasks` to leave interrupted tasks
paused after a restart. Choose **Resume** on a paused task to start its
agent again. For a systemd user unit, use a drop-in with an empty
`ExecStart=` followed by the unit's CyDo executable and
`server --no-resume-tasks` on a new `ExecStart=` line.

The flake's `service` unit already uses these settings. For your own unit, set
`KillMode=mixed` and `TimeoutStopSec=infinity` in the service's
`[Service]` section. On stop, systemd sends SIGTERM to the CyDo backend,
which asks its agents to exit and waits for them. If an agent stalls during
shutdown, run
`systemctl --user kill --kill-whom=main --signal=SIGTERM cydo.service`
to send the second signal and have CyDo force-kill the remaining agents.

When signalling CyDo directly, send SIGTERM to the backend PID only.

## HEIC attachments

On Linux, CyDo discovers `heif-dec` with the libde265 decoder, `jpegtran`,
and `bwrap` on the server's `PATH`. The Nix package supplies these tools.
CyDo checks the converter at startup and reports a reason when conversion
is unavailable. HEIC files containing multiple images are unsupported.

CyDo runs the converter in Bubblewrap unless sandboxing is disabled
globally. See `sandbox.isolate_processes` in the config.yaml template.
