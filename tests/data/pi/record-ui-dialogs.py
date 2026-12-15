"""Record the two-direction dialog fixture with stock Pi 1.8.0."""

import json
import os
from pathlib import Path
from queue import Queue
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread

EXTENSION = """
export default function (pi) {
  pi.registerCommand("relay-dialogs", {
    description: "Exercise the RPC UI relay",
    handler: async (_, { ui }) => {
      const [selected, confirmed] = await Promise.all([
        ui.select("Pick", ["a", "b"], { timeout: 5000 }),
        ui.confirm("Continue?", "Apply the change?", { timeout: 5000 }),
      ]);
      const declined = await ui.confirm("Retry?", "Try again?");
      const entered = await ui.input("Name", "Type a name", { timeout: 5000 });
      const edited = await ui.editor("Edit", "draft");
      const expired = await ui.select("Timeout", ["a", "b"], { timeout: 500 });
      ui.notify(`selected=${selected} confirmed=${confirmed} declined=${declined} input=${JSON.stringify(entered)} editor=${edited} timeout=${expired}`, "warning");
      ui.setStatus("relay", "ready");
      ui.setWidget("relay", ["widget"], { placement: "aboveEditor" });
      ui.setTitle("Relay title");
      ui.setEditorText("Next draft");
    },
  });
  pi.on("message_start", ({ message }, ctx) => {
    if (message.role === "user") {
      ctx.ui.notify("turn-catalog " + JSON.stringify(pi.getActiveTools()), "info");
    }
  });
}
"""


def record(proc):
    lines = []
    stdout = Queue()

    def read():
        for line in proc.stdout:
            stdout.put(line)
        stdout.put(None)

    reader = Thread(target=read)
    reader.start()

    def send(**record):
        line = (json.dumps(record, separators=(",", ":")) + "\n").encode()
        lines.append(line)
        proc.stdin.write(line)
        proc.stdin.flush()

    def receive():
        line = stdout.get(timeout=15)
        assert line is not None, "Pi exited before the expected record"
        lines.append(line)
        return json.loads(line)

    def expect(**expected):
        event = receive()
        assert all(event.get(key) == value for key, value in expected.items()), event
        return event

    def prompt(id, message):
        send(type="prompt", id=id, message=message, streamingBehavior="steer")

    def dialog(method, title):
        return expect(type="extension_ui_request", method=method, title=title)["id"]

    try:
        prompt("dialogs", "/relay-dialogs")
        pick = dialog("select", "Pick")
        confirm = dialog("confirm", "Continue?")
        send(type="extension_ui_response", id=pick, value="b")
        send(type="extension_ui_response", id=confirm, confirmed=True)
        send(type="extension_ui_response", id=dialog("confirm", "Retry?"), confirmed=False)
        send(type="extension_ui_response", id=dialog("input", "Name"), value="")
        send(type="extension_ui_response", id=dialog("editor", "Edit"), cancelled=True)
        expect(type="extension_ui_request", method="select", title="Timeout", timeout=500)
        expect(type="extension_ui_request", method="notify", notifyType="warning",
               message='selected=b confirmed=true declined=false input="" editor=undefined timeout=undefined')
        for method in ("setStatus", "setWidget", "setTitle", "set_editor_text"):
            expect(type="extension_ui_request", method=method)
        expect(type="response", id="dialogs", command="prompt", success=True)

        prompt("turn", "Say hello")
        expect(type="response", id="turn", command="prompt", success=True)
        catalog = False
        while (event := receive())["type"] != "agent_settled":
            assert event["type"] not in ("extension_error", "auto_retry_start"), event
            if event.get("method") == "notify":
                assert event["notifyType"] == "info" and event["message"].startswith("turn-catalog ")
                catalog = True
        assert catalog and event["aborted"] is False
        send(type="get_entries", id="entries")
        expect(type="response", command="get_entries", id="entries", success=True)

        proc.stdin.close()
        assert proc.wait(timeout=10) == 0
        reader.join()
        while (line := stdout.get_nowait()) is not None:
            lines.append(line)
    finally:
        if proc.poll() is None:
            proc.kill()
        reader.join()

    return b"".join(lines)


def main(pi, output):
    pi = str(Path(pi).absolute())
    assert subprocess.check_output([pi, "--version"], text=True).strip() == "1.8.0"
    mock = Path(__file__).resolve().parents[2] / "mock-api" / "server.mjs"
    with TemporaryDirectory() as temp:
        root = Path(temp)
        profile = root / "profile"
        profile.mkdir()
        extension = root / "relay.mjs"
        extension.write_text(EXTENSION)
        env = dict(os.environ, HOME=temp, XDG_CONFIG_HOME=str(root / "config"),
                   PI_CODING_AGENT_DIR=str(profile), MOCK_API_PORT="0")
        with subprocess.Popen(["node", str(mock)], cwd=root, env=env,
                              stdout=subprocess.PIPE, text=True) as server:
            try:
                for line in server.stdout:
                    if match := re.search(r"Mock API server .*http://127\.0\.0\.1:(\d+)", line):
                        port = match[1]
                        break
                else:
                    raise RuntimeError("The mock provider did not start")

                for name, value in {
                    "models": {"providers": {"anthropic": {"baseUrl": f"http://127.0.0.1:{port}"}}},
                    "auth": {"anthropic": {"type": "api_key", "key": "test-key-mock"}},
                    "settings": {"defaultProvider": "anthropic", "defaultModel": "claude-sonnet-4-6"},
                }.items():
                    (profile / f"{name}.json").write_text(json.dumps(value))

                argv = [
                    pi, "--mode", "rpc", "--agent-dir", str(profile),
                    "--session-dir", str(root / "sessions"), "--no-extensions", "--no-mcp",
                    "--no-prompt-templates", "--tools", "read,bash", "-e", str(extension),
                ]
                with subprocess.Popen(argv, cwd=root, env=env, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE) as proc:
                    Path(output).write_bytes(record(proc))
            finally:
                server.terminate()
                server.wait(timeout=10)


if __name__ == "__main__":
    main(*sys.argv[1:])
