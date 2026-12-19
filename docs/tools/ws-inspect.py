#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p python3Packages.websockets
#!nix-shell -I nixpkgs=https://github.com/NixOS/nixpkgs/archive/917fec990948658ef1ccd07cef2a1ef060786846.tar.gz
"""
CyDo WebSocket inspector — connect to the backend and inspect live state.

Set CYDO_SESSION to the directory containing cydo-url and cydo-session.txt.

Usage:
  ./docs/tools/ws-inspect.py login <dir> <tid>  # create an operator session
  ./docs/tools/ws-inspect.py logout <dir>       # revoke the operator session
  ./docs/tools/ws-inspect.py                    # list tasks
  ./docs/tools/ws-inspect.py tasks              # list tasks
  ./docs/tools/ws-inspect.py history 3          # fetch full history for task 3
  ./docs/tools/ws-inspect.py watch              # stream all live events
  ./docs/tools/ws-inspect.py watch 3            # stream events for task 3 only
  ./docs/tools/ws-inspect.py send '{"type":...}' ...         # send raw requests, print replies for $CYDO_WAIT s
"""

import asyncio
import http.client
import http.cookiejar
import json
import os
from pathlib import Path
import signal
import socket
import ssl
import sys
from urllib.parse import urlsplit, urlunsplit

import websockets


def _session_dir():
    directory = os.environ.get("CYDO_SESSION")
    if not directory:
        raise SystemExit("Set CYDO_SESSION to the CyDo session directory.")
    return Path(directory)


def _load_jar(directory):
    jar = http.cookiejar.MozillaCookieJar(directory / "cydo-session.txt")
    jar.load(ignore_discard=True, ignore_expires=True)
    return jar


def _cookie(jar):
    return "; ".join(f"{cookie.name}={cookie.value}" for cookie in jar)


def _base(directory):
    return (directory / "cydo-url").read_text().strip()


def _tls_context():
    # The deployment certificate may name the public host instead of localhost.
    return ssl._create_unverified_context()


class ControlConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=10)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.timeout)
        self.sock.connect(str(self.path))


def _request(connection, method, path, headers, body=None):
    try:
        connection.request(method, path, body=body, headers=headers)
        response = connection.getresponse()
        return response, response.read()
    finally:
        connection.close()


def _http(base, method, path, headers):
    parts = urlsplit(base)
    if parts.scheme == "https":
        connection = http.client.HTTPSConnection(parts.netloc, timeout=10, context=_tls_context())
    else:
        connection = http.client.HTTPConnection(parts.netloc, timeout=10)
    try:
        connection.request(method, path, headers=headers)
        with connection.getresponse() as response:
            return response
    finally:
        connection.close()


def _expect_status(response, expected, operation):
    if response.status != expected:
        raise ValueError(f"{operation}: expected HTTP {expected}, got {response.status}")


def _revoke(base, cookie):
    headers = {"Cookie": cookie, "Origin": base}
    response = _http(base, "POST", "/_/auth/logout", headers)
    if response.status not in (303, 401):
        raise ValueError(f"Logout: expected HTTP 303 or 401, got {response.status}")
    _expect_status(_http(base, "GET", "/_/auth/status", headers), 401, "Revocation check")


def _login_link():
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    runtime = Path(xdg) / "cydo" if xdg else Path(f"/tmp/cydo-{os.getuid()}")
    control = runtime / "control" / "control.sock"
    try:
        response, body = _request(
            ControlConnection(control), "POST", "/control/login-link",
            {"Content-Type": "application/json"}, b'{"next":"/"}',
        )
    except OSError as exc:
        raise ValueError(f"Cannot reach the CyDo control socket at {control}: {exc}") from exc
    if not 200 <= response.status < 300:
        raise ValueError(f"Login link request failed with HTTP {response.status}: {body.decode(errors='replace')}")

    return json.loads(body)["url"]


def _jar_text(parts, cookie):
    name, value = cookie.split("=", 1)
    secure = "TRUE" if parts.scheme == "https" else "FALSE"
    return (
        "# Netscape HTTP Cookie File\n"
        f"#HttpOnly_{parts.hostname}\tFALSE\t/\t{secure}\t0\t{name}\t{value}\n"
    )


def login(directory, tid):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    jar_path = directory / "cydo-session.txt"
    try:
        fd = os.open(jar_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError as exc:
        raise ValueError("A session already exists or login is in progress. Use another directory.") from exc

    # Raise synchronously so an asyncio runner cannot defer cleanup past login.
    previous_handlers = {}
    cookie = ""
    saved = False
    try:
        with os.fdopen(fd, "w") as jar:
            for sig in (signal.SIGINT, signal.SIGTERM):
                previous_handlers[sig] = signal.signal(sig, signal.default_int_handler)
            parts = urlsplit(_login_link())
            if parts.path != "/_/auth/link" or not parts.query.startswith("token="):
                raise ValueError("The login link has no token. CyDo authentication is disabled.")
            base = urlunsplit((parts.scheme, parts.netloc, "", "", ""))
            (directory / "cydo-url").write_text(base + "\n")
            # Keep the new credential recoverable before delivering a pending signal.
            previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            try:
                response = _http(base, "GET", f"{parts.path}?{parts.query}", {"User-Agent": f"cydo-operator task {tid}"})
                cookie = response.headers.get("Set-Cookie", "").partition(";")[0]
                if cookie:
                    jar.write(_jar_text(parts, cookie))
                    jar.flush()
                    saved = True
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)

        _expect_status(response, 303, "Redeem login link")
        if not cookie:
            raise ValueError("Redeeming the login link did not return a session cookie.")
        _expect_status(_http(base, "GET", "/_/auth/status", {"Cookie": cookie}), 204, "Session check")
    except BaseException as exc:
        if cookie:
            try:
                _revoke(base, cookie)
            except (Exception, KeyboardInterrupt) as cleanup_error:
                try:
                    if not saved:
                        jar_path.write_text(_jar_text(parts, cookie))
                except OSError as save_error:
                    raise ValueError(
                        f"Login failed ({exc}); revocation failed ({cleanup_error}); "
                        f"could not save the cookie ({save_error}). Revoke the session in Settings."
                    ) from save_error
                raise ValueError(
                    f"Login failed ({exc}); revocation failed ({cleanup_error}). Run logout {directory!s}"
                ) from cleanup_error
        _remove_session_files(directory)
        raise
    finally:
        for sig, previous in previous_handlers.items():
            signal.signal(sig, previous)


def logout(directory):
    jar_path = directory / "cydo-session.txt"
    if jar_path.exists() and jar_path.stat().st_size:
        _revoke(_base(directory), _cookie(_load_jar(directory)))
    _remove_session_files(directory)


def _remove_session_files(directory):
    (directory / "cydo-session.txt").unlink(missing_ok=True)
    (directory / "cydo-url").unlink(missing_ok=True)


def _connect(directory):
    """Open the WebSocket with the session cookie and a matching Origin."""
    base = _base(directory)
    parts = urlsplit(base)
    secure = parts.scheme == "https"
    url = urlunsplit(("wss" if secure else "ws", parts.netloc, "/_/ws", "", ""))
    return websockets.connect(
        url, ssl=_tls_context() if secure else None, origin=base,
        additional_headers={"Cookie": _cookie(_load_jar(directory))}, max_size=None,
    )


def _text(raw):
    """Decode a frame like the browser's TextDecoder (invalid bytes become U+FFFD)."""
    return raw if isinstance(raw, str) else raw.decode("utf-8", "replace")


async def list_tasks():
    """Print catalog rows, decoding omitted title, alive and parent values."""
    async with _connect(_session_dir()) as ws:
        tasks = {}
        while True:
            msg = json.loads(_text(await asyncio.wait_for(ws.recv(), timeout=5)))
            frame_type = msg.get("type")
            if frame_type in ("task_catalog_updated", "task_updated"):
                row = msg["task"]
                tasks[row["tid"]] = row
            elif frame_type == "task_deleted":
                tasks.pop(msg["tid"], None)
            elif frame_type == "tasks_list":
                for row in msg["tasks"]:
                    tasks[row["tid"]] = row
                if msg.get("complete") is not True:
                    continue
                if not tasks:
                    print("No tasks.")
                    return
                for _, t in sorted(tasks.items()):
                    tid = t["tid"]
                    title = t.get("title", "(untitled)")
                    status = t["status"]
                    alive = t.get("alive", False)
                    parent = t.get("parent_tid", 0)
                    indicator = "*" if alive else " "
                    parent_str = f"  parent={parent}" if parent else ""
                    print(f"  {indicator} [{tid:>3}] {status:<10} {title}{parent_str}")
                return


async def fetch_history(tid: int):
    """Request and print full history for a task."""
    async with _connect(_session_dir()) as ws:
        # Drain the complete initial snapshot.
        while True:
            msg = json.loads(_text(await asyncio.wait_for(ws.recv(), timeout=5)))
            if msg.get("type") == "tasks_list" and msg.get("complete") is True:
                break

        # Request history
        await ws.send(json.dumps({"type": "request_history", "tid": tid}))

        while True:
            msg = json.loads(_text(await asyncio.wait_for(ws.recv(), timeout=10)))
            if msg.get("type") == "task_history_end" and msg.get("tid") == tid:
                break
            # Print each history event
            if msg.get("tid") == tid:
                event = msg.get("event")
                user_event = msg.get("unconfirmedUserEvent")
                if event:
                    etype = event.get("type", "?")
                    subtype = event.get("subtype", "")
                    label = f"{etype}.{subtype}" if subtype else etype
                    # For assistant messages, show text preview
                    if etype == "assistant":
                        content = event.get("message", {}).get("content", [])
                        text = "".join(
                            b.get("text", "") for b in content if b.get("type") == "text"
                        )
                        preview = text[:200].replace("\n", "\\n")
                        print(f"  {label}: {preview}")
                    elif etype == "user":
                        content = event.get("message", {}).get("content", "")
                        if isinstance(content, str):
                            preview = content[:200].replace("\n", "\\n")
                        else:
                            preview = str(content)[:200]
                        print(f"  {label}: {preview}")
                    else:
                        print(f"  {label}")
                elif user_event:
                    content = user_event.get("message", {}).get("content", "")
                    preview = str(content)[:200].replace("\n", "\\n")
                    print(f"  user (unconfirmed): {preview}")


async def watch(tid_filter: int | None = None):
    """Stream live events (optionally filtered to one task)."""
    connection = _connect(_session_dir())
    async with connection as ws:
        print(f"Connected to {connection.uri}, streaming events" +
              (f" for task {tid_filter}" if tid_filter is not None else "") +
              "... (Ctrl+C to stop)")
        task_count = 0
        while True:
            raw = await ws.recv()
            msg = json.loads(_text(raw))
            msg_tid = msg.get("tid")

            # Skip initial bulk messages unless watching all
            if msg.get("type") == "tasks_list":
                task_count += len(msg.get("tasks", []))
                if tid_filter is None:
                    complete = " (complete)" if msg.get("complete") is True else ""
                    print(f"[init] tasks_list: {len(msg.get('tasks', []))} entries, {task_count} total{complete}")
                continue
            if msg.get("type") == "workspaces_list":
                if tid_filter is None:
                    print(f"[init] workspaces_list: {len(msg.get('workspaces', []))} entries")
                continue

            if tid_filter is not None and msg_tid != tid_filter:
                continue

            # Format the event compactly
            event = msg.get("event")
            user_event = msg.get("unconfirmedUserEvent")
            ts = msg.get("timestamp", "")
            prefix = f"[{ts}] tid={msg_tid}"

            if event:
                etype = event.get("type", "?")
                subtype = event.get("subtype", "")
                label = f"{etype}.{subtype}" if subtype else etype

                if etype == "assistant":
                    content = event.get("message", {}).get("content", [])
                    text = "".join(
                        b.get("text", "") for b in content if b.get("type") == "text"
                    )
                    preview = text[:300].replace("\n", "\\n")
                    print(f"{prefix} {label}: {preview}")
                elif etype in ("exit", "stderr"):
                    print(f"{prefix} {label}: {json.dumps(event)}")
                else:
                    # For tool_use, result, system etc — show type + truncated JSON
                    compact = json.dumps(event, ensure_ascii=False)
                    if len(compact) > 400:
                        compact = compact[:400] + "..."
                    print(f"{prefix} {label}: {compact}")
            elif user_event:
                content = user_event.get("message", {}).get("content", "")
                preview = str(content)[:200].replace("\n", "\\n")
                print(f"{prefix} user(unconfirmed): {preview}")
            elif msg.get("type") == "title_update":
                print(f"{prefix} title_update: {msg.get('title', '')}")
            elif msg.get("type") == "task_created":
                print(f"{prefix} task_created: workspace={msg.get('workspace', '')}")
            else:
                compact = json.dumps(msg, ensure_ascii=False)
                if len(compact) > 400:
                    compact = compact[:400] + "..."
                print(f"{prefix} {msg.get('type', '?')}: {compact}")


async def send_raw(payloads, seconds: float):
    """Send JSON payloads after the initial snapshot, then print replies."""
    async with _connect(_session_dir()) as ws:
        while True:
            msg = json.loads(_text(await asyncio.wait_for(ws.recv(), timeout=10)))
            if msg.get("type") == "tasks_list" and msg.get("complete") is True:
                break
        for p in payloads:
            await ws.send(p)
        loop = asyncio.get_running_loop()
        end = loop.time() + seconds
        while (left := end - loop.time()) > 0:
            try:
                raw = await asyncio.wait_for(ws.recv(), timeout=left)
            except asyncio.TimeoutError:
                break
            print(_text(raw))


async def main():
    args = sys.argv[1:]
    cmd = args[0] if args else "tasks"

    if cmd == "login" and len(args) == 3:
        login(Path(args[1]), int(args[2]))
    elif cmd == "logout" and len(args) == 2:
        logout(Path(args[1]))
    elif cmd == "tasks":
        await list_tasks()
    elif cmd == "history" and len(args) >= 2:
        await fetch_history(int(args[1]))
    elif cmd == "watch":
        tid = int(args[1]) if len(args) >= 2 else None
        await watch(tid)
    elif cmd == "send" and len(args) >= 2:
        await send_raw(args[1:], float(os.environ.get("CYDO_WAIT", "5")))
    else:
        print(__doc__.strip())
        sys.exit(1)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        if sys.argv[1:2] in (["login"], ["logout"]):
            sys.exit(130)
    except (OSError, ValueError, http.client.HTTPException, websockets.WebSocketException) as exc:
        sys.exit(f"CyDo: {exc}")
