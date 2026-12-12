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

## HTML and SVG previews

CyDo renders agent-written HTML and SVG from a separate hostname that never
receives CyDo's cookies. On `localhost`, previews work without setup.

For remote access, create a DNS name such as `cydo-content.example.net`. Prefer a
separate registrable domain. A same-site subdomain also works with CyDo's
host-only cookies. Forward both hostnames to the same backend, preserving each
original `Host` header. Make sure your TLS certificates cover both names.
Start CyDo with `CYDO_CONTENT_HOST=cydo-content.example.net`. Without a configured
content host, remote HTML and SVG are available as source.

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

Set environment variables such as `CYDO_LISTEN_ADDRESS` or `CYDO_TLS_CERT`
in a drop-in, `~/.config/systemd/user/cydo.service.d/local.conf`:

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
