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
a [drop-in](#environment-and-logs).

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
  On Linux, an empty value lets the kernel choose an abstract socket name, which CyDo logs.
  The TCP loopback restriction for disabled authentication does not apply to
  Unix sockets. In this mode, `cydo open` cannot produce a login link.
- On Linux, `CYDO_TLS_CERT` and `CYDO_TLS_KEY` are paths to the PEM certificate
  chain and private key. Setting either enables HTTPS, so set both and use the
  full certificate chain. Linux rejects either of the Windows TLS variables.
- On Windows, set `CYDO_TLS_PFX` to the path of a PKCS#12 bundle containing
  exactly one certificate and its private key. Extra private keys in the
  bundle are imported and remain in the Windows machine key store. The server
  certificate must be signed directly by a CA trusted by the clients. SChannel
  does not send intermediate certificates supplied in the bundle. Set
  `CYDO_TLS_PFX_PASSWORD` if the bundle is password-protected. Windows rejects
  either of the Linux TLS variables. CyDo deletes the imported machine key
  on exit, including after a failed startup. A crash, forced kill, or power
  loss can leave a key file under `%ProgramData%/Microsoft/Crypto/Keys` or
  `%ProgramData%/Microsoft/Crypto/RSA/MachineKeys`. Restart CyDo after
  replacing the certificate files on either platform.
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

## Browser storage

To show the task list sooner after a reload, the browser keeps a copy of it in
IndexedDB (database `cydo-catalog`): each task's sidebar row, including its
title, project path and saved composer draft. Transcripts are not stored. A
snapshot of the rows is compressed and encrypted with AES-256-GCM. Next to it, a
second record holds the unarchived top-level tasks of that snapshot and the
number of children of each top-level task, compressed and encrypted the same
way; a page without an opened task shows these first. Later changes are appended
to a journal, encrypted but not compressed.

Some of the copy is visible in plaintext: the server's epoch, revision numbers,
the key ID, the number of journal entries and the size of each record.

The server derives the key from a random secret it keeps in memory and from the
sign-in session, and sends it over the authenticated connection. The browser
keeps it in memory only. A page opened after you have signed out, signed out
everywhere or changed the password, after the session expired or was revoked,
or after the server restarted cannot read the cached task data. A page that was
already open may still hold the key in memory. With authentication disabled,
any local client gets the key.

Signing out and finding the session ended also try to delete the copy. Signing
out does not wait for the deletion to finish. After you sign out, the encrypted
copy may stay on disk, unreadable to newly opened pages, until the next sign-in
in that browser overwrites it: the browser may refuse storage access, or another
tab may be using the database at that moment. A tab that has not yet noticed the
sign-out may still write a copy under its old key, and so may one that signed
out before receiving a key. Such a copy can replace a newer session's cache.
Each case costs one full download of the task list.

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

CyDo ships a systemd user unit, `cydo.service`, in the flake's `service`
package and the release tarball. If you write your own unit, start from
[packaging/cydo.service](../packaging/cydo.service), whose comments explain
each setting.

### With Nix

The flake's `service` package includes the unit with `ExecStart` pointing
into the build, together with the `cydo` CLI. Build it to an out-link, which keeps it from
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

### From the release tarball

The tarball contains `cydo/cydo.service` with a placeholder in `ExecStart=`.
The extraction path must contain only ASCII letters, digits, `/`, `.`,
`_` and `-`. Run these commands from the directory where you extracted
the tarball.

```bash
mkdir -p ~/.config/systemd/user
sed "s|@cydo@|$PWD/cydo/cydo|" cydo/cydo.service > ~/.config/systemd/user/cydo.service
systemctl --user daemon-reload && systemctl --user enable --now cydo
```

To update, save the new `cydo-linux-x64.tar.gz` in the same extraction
directory. Extract it into a staging directory before replacing the
installed bundle and reinstalling the unit.

```bash
staging=$(mktemp -d ./cydo-update.XXXXXX) &&
  tar -xzf cydo-linux-x64.tar.gz -C "$staging" &&
  chmod -R u+w cydo &&
  rm -r -- cydo &&
  mv -- "$staging/cydo" ./cydo &&
  rmdir -- "$staging" &&
  sed "s|@cydo@|$PWD/cydo/cydo|" cydo/cydo.service > ~/.config/systemd/user/cydo.service &&
  systemctl --user daemon-reload &&
  systemctl --user restart cydo
```

Use `cydo/cydo` for CLI commands such as `cydo passwd`.

### Environment and logs

A user service starts with your systemd user manager's environment. Set the
[server environment variables](#server-environment), a `PATH` that contains the
[runtime tools](#runtime-tools), and the values your `sandbox.env` templates
read in the drop-in `~/.config/systemd/user/cydo.service.d/local.conf`.

```ini
[Service]
Environment=CYDO_LISTEN_ADDRESS=*
Environment=CYDO_TLS_CERT=/path/to/fullchain.pem CYDO_TLS_KEY=/path/to/key.pem
```

Uncaught errors are logged with a stack trace. Read the log with
`journalctl --user -u cydo`.

As a user service, CyDo can apply per-agent memory, process, and CPU limits. See
`sandbox.limits` and `total_agent_limits` in the config.yaml template
for the settings and their systemd requirements.

Run `loginctl enable-linger` to keep your user services running after you log out.

### Transient services

Use `systemd-run` to start CyDo as a transient user service. Pass variables
from your shell with `--setenv`.

```bash
systemd-run --user --unit=cydo --setenv=EDITOR cydo
```

For a development build, run the following command.

```bash
systemd-run --user --pty --same-dir --wait --collect --unit=cydo-dev --setenv=EDITOR ./build/cydo
```

Use the shipped unit for a long-running installation so CyDo can coordinate
[restarts and shutdown](#restarts-and-shutdown).

## Restarts and shutdown

Start CyDo with `cydo server --no-resume-tasks` to leave interrupted tasks
paused after a restart. Choose **Resume** on a paused task to start its
agent again. For a systemd user unit, use a drop-in with an empty
`ExecStart=` followed by the unit's CyDo executable and
`server --no-resume-tasks` on a new `ExecStart=` line.

Run `cydo stop` to ask the backend to shut down gracefully over its private
control endpoint. The command uses the same runtime directory as `cydo open`.
It prints a waiting message and waits without a timeout for the backend to
close the endpoint. If agents stall, run `cydo stop --force` from another
shell to force-kill the remaining agents. Ctrl-C interrupts the waiting client.

The command exits with status 0 once the endpoint closes. It exits with
status 2 and reports that no backend is running if it finds no listener.
Other errors, such as access denied or rejection by the backend, exit with
status 1.

The shipped unit lets CyDo coordinate shutdown. On stop, systemd sends
SIGTERM to the CyDo backend, which asks its agents to exit and waits for
them. If an agent stalls during shutdown, run
`systemctl --user kill --kill-whom=main --signal=SIGTERM cydo.service`
to send the second signal and have CyDo force-kill the remaining agents.

A signal that arrives while CyDo is starting takes effect once startup has finished.

When signalling CyDo directly, send SIGTERM to the backend PID only.

## Waiting for a task in a shell

On Linux, `cydo wait-task <tid>` waits until task `<tid>` has ended, then
prints `completed` or `failed`. It reaches the running server through the
socket named by `CYDO_SOCKET`, or else `mcp.sock` in the runtime directory
that `cydo open` uses. It exits with status 0 once the task has ended, also
when the task failed, and with status 2 for every error.

## HEIC attachments

On Linux, CyDo discovers `heif-dec` with the libde265 decoder, `jpegtran`,
and `bwrap` on the server's `PATH`. The Nix package supplies these tools.
CyDo checks the converter at startup and reports a reason when conversion
is unavailable. HEIC files containing multiple images are unsupported.

CyDo runs the converter in Bubblewrap unless sandboxing is disabled
globally. See `sandbox.isolate_processes` in the config.yaml template.
