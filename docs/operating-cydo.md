# Operating CyDo from a task

A task can use the same WebSocket API as the browser to triage drafts,
oversee tasks, or restore cancelled trees. The task sandbox deliberately
hides the control socket. Use UnsandboxedCommand with per-call approval
or Claude auto mode to run commands that need access outside the sandbox.

Only `login` needs the control socket. `logout` and the WebSocket
commands need only network access to the server, so they work from a
sandbox that allows connections to it.

## Session lifecycle

When restarting the backend, use `cydo server --no-resume-tasks` to leave
interrupted tasks paused. Click the highlighted Pause button showing the
Continue icon to resume startup recovery for that task. Tasks already paused
stay paused across a restart with or without the flag.

Use [ws-inspect.py](tools/ws-inspect.py) and a fresh private session
directory. The login link is valid for 60 seconds. Run `login`, and any other
command that touches the control socket, via UnsandboxedCommand or with
Claude auto-mode approval.
Point `realpath` at the script in the CyDo checkout and set `taskdir` to
the absolute path of your task directory. Set up cleanup before login
so logout runs even if login fails.

```bash
ws=$(realpath /path/to/cydo/docs/tools/ws-inspect.py) || exit
session=$(mktemp -d "$taskdir/cydo-session.XXXXXX") || exit
trap '
  status=$?
  "$ws" logout "$session" || exit $?
  exit "$status"
' EXIT
"$ws" login "$session" "$tid" || exit
export CYDO_SESSION="$session"
# Run the operator commands in this shell.
```

If cleanup fails and the cookie is available, run `logout` with the same
session directory. Do not run `logout` while `login` is running in the
same directory, and a session lost to a transport failure during login
appears in the sessions list under `cydo-operator task <tid>` until you
revoke it there or it expires.

The script saves `cydo-url` and `cydo-session.txt`, a Netscape
cookie jar. A forgotten session appears under `cydo-operator task <tid>`
in the sessions list in Settings. The idle timeout defaults to seven
days and is configurable through `auth.session_lifetime`. A password
change revokes the session.

For a client without the script, the HTTP sequence is:

```text
POST /control/login-link   {"next":"/"}  -> 2xx, JSON with url
GET  /_/auth/link?token=…    User-Agent: cydo-operator task <tid> -> 303, Set-Cookie
GET  /_/auth/status          Cookie: <session cookie> -> 204
POST /_/auth/logout          Cookie: <session cookie>, Origin: <base URL> -> 303 or 401 if already invalid
GET  /_/auth/status          Same Cookie: <session cookie> -> 401
```

Send the first request with JSON content type over the Unix socket at
`$XDG_RUNTIME_DIR/cydo/control/control.sock`, or
`/tmp/cydo-<uid>/control/control.sock` when `XDG_RUNTIME_DIR` is empty.
Use the base URL from the login link for the remaining requests. Capture
the cookie directly from the redeem response without following redirects.
Logout requires a matching Origin. Omitting it produces HTTP 403 and
leaves the session active. Delete the local cookie after verifying revocation.

When authentication is disabled, the login link has no token and the
client can connect to `/_/ws` without a cookie.

## WebSocket connection

Connect to `/_/ws` using `wss://` when TLS is enabled. Origin is optional
for WebSocket connections. If sent, its hostname and effective port
must match Host. The tool skips TLS
certificate verification for deployments whose certificate names the public
host instead of localhost.

Offer the `permessage-deflate` extension to reduce initial download size.
Decode JSON in binary frames as UTF-8 with replacement for invalid bytes.
Allow messages without a size limit because the initial snapshot can
span several megabytes. Wait for a `tasks_list` frame with `complete: true` before sending
requests. Connect with `/_/ws?focus=<tid>` to include a task, its ancestors and
its direct children alongside the sidebar roots in the first list packet.
The TID must be a positive integer. An unknown TID leaves the usual packet
order in place. A live catalog update may precede the task's list row while
the list is incomplete. Apply rows and `task_deleted` in arrival order.
Each live catalog update and deletion has a strictly increasing `catalog_rev`
on its socket. The complete packet carries the server's `catalog_epoch`
and current `catalog_rev`, which may equal the most recent delta revision.

Append `&focus_history=1` when connecting with a focus whose history has
no retained checkpoint. If the first packet carries `history_tid`, register
a pending reply for that task using the initial budget from `server_status`.
The server queues the usual history request immediately after sending the
packet. The reply includes task details, replay rows and the task state
snapshot, and ends with `task_history_end`, which establishes live delivery.
Use an explicit request for a checkpoint resume or an importable preview.

Each catalog row requires `tid`, `status` and `child_count`. Other row fields
omit their defaults. A missing `effective_cwd` uses `project_path`, and an
empty value indicates that no effective directory is available. The optional
`draft_images` array uses the enclosing message's `draft_images_seq`.

A live `task_updated` carries a catalog row in `task` and per-task metadata
in `details`. Both `task_catalog_updated` and the catalog list carry rows only.
Rows carry the entry point, saved agent and binding, configured driver,
overrides, and launch and attachment errors so a pending draft can open
before requesting history. The server sends `task_details`
for the requested task immediately before `task_history_start`,
`task_history_resume`, or the history error if the task still exists. Keep
those details when a later catalog row arrives on the same connection.

Raw WebSocket clients send messages with `seal_draft`.

The notification worker connects to `/_/ws?feed=attention` with the same session
authentication and receives an `attention_snapshot` with the protocol fingerprint
and the tasks that need attention. Entries contain the task ID, title, notification
body, and route project (workspace and name, or null when the configured workspace
no longer covers the project). Subsequent `task_attention` updates include those
fields and the attention flag. Sending application data on this feed closes the
connection.

## Protocol sources

- Requests are defined by the senders in [connection.ts](../web/src/connection.ts),
  the `WsMessage` struct in [model.d](../source/cydo/domain/tasks/model.d),
  the dispatch switch in [app.d](../source/cydo/server/app.d), and typed request
  DTOs in [protocol/package.d](../source/cydo/protocol/package.d).
- Server events are documented in [protocol/package.d](../source/cydo/protocol/package.d)
  and emitted as TypeScript types at build time by [protocol/typescript.d](../source/cydo/protocol/typescript.d).
  See [protocol.ts](../web/src/protocol.ts) for the frontend event union.

Find the request's `type:` in `connection.ts`, then read its handler in
`app.d`. The server silently ignores unknown request types. Check for an
observable reply or event after sending a request.

## Commands

With `CYDO_SESSION` set, `tasks` lists the initial snapshot,
`history <tid>` prints task history, and `watch [tid]` streams live events.
Omit the task ID from `watch` to see all events. Use Ctrl-C to stop watching.
`send` prints arriving frames for `CYDO_WAIT` seconds, defaulting to five.

## Growing the tools

Put shared helpers in `docs/tools/`, as subcommands or siblings that
reuse the connection logic. Record what you verified them against in the
commit. Keep deployment-specific scripts out of Git and update this guide
when an operator runs into a documentation gap.

If `operating-cydo.local.md` exists beside this guide in the CyDo checkout,
read it for deployment details.
