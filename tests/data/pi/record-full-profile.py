"""Record the Unit 3 full-profile RPC fixtures with stock Pi 1.8.0."""

import json
import os
from pathlib import Path
from queue import Queue
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread

EXTENSION = """
import { existsSync, writeFileSync } from "node:fs";

export default function (pi) {
  const startupGate = process.env.STARTUP_FOREIGN_GATE;
  if (startupGate) {
    pi.on("session_start", () => {
      void pi.sendUserMessage('reply with "startup-foreign"');
    });
    pi.on("before_agent_start", async () => {
      while (!existsSync(startupGate))
        await new Promise((resolve) => setTimeout(resolve, 20));
    });
  }
  pi.registerCommand("ping", {
    description: "Notify only",
    handler: async (args, { ui }) => {
      ui.notify(`ping:${args.trim() || "idle"}`, "info");
    },
  });

  let waitDone;
  pi.on("agent_end", () => {
    const resolve = waitDone;
    waitDone = undefined;
    resolve?.();
  });

  pi.registerCommand("awaited", {
    description: "Await a foreign user message",
    handler: async () => {
      const done = new Promise((resolve) => { waitDone = resolve; });
      pi.sendUserMessage('reply with "awaited-foreign"');
      await done;
    },
  });

  pi.on("tool_execution_start", (event) => {
    const cmd = String(event.args?.command ?? "");
    if (event.toolName === "bash" && cmd.includes("queue-foreign-marker")) {
      pi.sendUserMessage('reply with "ext-steer"', { deliverAs: "steer" });
      pi.sendUserMessage('reply with "ext-followup"', { deliverAs: "followUp" });
    }
  });

  pi.registerCommand("compact-ext", {
    description: "Start manual compaction through the extension API",
    handler: (_args, ctx) => {
      ctx.compact();
    },
  });

  pi.registerCommand("custom-turn", {
    description: "Start a custom-opened turn on a fresh session",
    handler: () => {
      pi.sendMessage({
        customType: "probe_opener",
        content: "Opened by custom",
        display: true,
      }, { triggerTurn: true });
    },
  });

  pi.registerCommand("custom-display", {
    description: "Emit display:true and display:false custom messages",
    handler: async () => {
      pi.sendMessage({
        customType: "probe_note",
        content: "Visible custom note",
        display: true,
      }, { triggerTurn: false });
      pi.sendMessage({
        customType: "probe_hidden",
        content: "Hidden custom note",
        display: false,
      }, { triggerTurn: false });
    },
  });

  pi.registerCommand("replace", {
    description: "Replace the session",
    handler: async (_args, ctx) => {
      await ctx.newSession();
    },
  });

  pi.registerCommand("rewind-tree", {
    description: "Navigate to the first entry in the session tree",
    handler: async (_args, ctx) => {
      const entries = ctx.sessionManager.getEntries();
      const first = entries[0];
      if (!first) throw new Error("No entries to navigate to");
      await ctx.navigateTree(first.id);
    },
  });

  pi.registerCommand("boom", {
    description: "Throw an extension error",
    handler: async () => {
      throw new Error("probe extension boom");
    },
  });
}
"""


class Session:
    def __init__(self, proc):
        self.proc = proc
        self.lines = []
        self.stdout = Queue()
        self.reader = Thread(target=self._read)
        self.reader.start()

    def _read(self):
        for line in self.proc.stdout:
            self.stdout.put(line)
        self.stdout.put(None)

    def send(self, **record):
        line = (json.dumps(record, separators=(",", ":")) + "\n").encode()
        self.lines.append(line)
        self.proc.stdin.write(line)
        self.proc.stdin.flush()

    def receive(self, timeout=20):
        try:
            line = self.stdout.get(timeout=timeout)
        except Exception:
            tail = [l.decode(errors="replace").strip() for l in self.lines[-10:]]
            raise TimeoutError(f"Timed out receiving; last lines:\n" + "\n".join(tail))
        assert line is not None, "Pi exited before the expected record"
        self.lines.append(line)
        return json.loads(line)

    def expect(self, **expected):
        event = self.receive()
        assert all(event.get(k) == v for k, v in expected.items()), event
        return event

    def wait_for(self, predicate, timeout=20, desc=""):
        import time
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"Timed out waiting for {desc}; last lines: {self.lines[-5:]}")
            event = self.receive(timeout=rem)
            if predicate(event):
                return event

    def prompt(self, id, message):
        self.send(type="prompt", id=id, message=message, streamingBehavior="steer")

    def close(self):
        try:
            self.proc.stdin.close()
            assert self.proc.wait(timeout=15) == 0
            self.reader.join()
            while (line := self.stdout.get_nowait()) is not None:
                self.lines.append(line)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            self.reader.join()
        return b"".join(self.lines)


def run_case(pi, root, env, profile, case_name, fn, extra_env=None):
    sessions_dir = root / f"sessions-{case_name}"
    sessions_dir.mkdir()
    ext = root / "full-profile-ext.mjs"
    if case_name == "rpc-foreign-compaction":
        compaction_profile = root / "compaction-profile"
        shutil.copytree(profile, compaction_profile)
        profile = compaction_profile
        settings_path = profile / "settings.json"
        settings = json.loads(settings_path.read_text())
        settings["compaction"] = {"keepRecentTokens": 1}
        settings_path.write_text(json.dumps(settings))
        extra_env = {"PI_CODING_AGENT_DIR": str(profile)}
    argv = [
        pi, "--mode", "rpc", "--agent-dir", str(profile),
        "--session-dir", str(sessions_dir), "--no-prompt-templates",
        "-e", str(ext),
    ]
    case_env = dict(env, **extra_env) if extra_env else env
    with subprocess.Popen(argv, cwd=root, env=case_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        s = Session(proc)
        try:
            fn(s, root)
            data = s.close()
        except BaseException:
            proc.kill()
            s.reader.join(timeout=5)
            raise
    journals = sorted(sessions_dir.glob("*.jsonl"))
    return data, journals


def case_foreign_steer(s, root):
    started = root / "steer.started"
    release = root / "steer.release"
    cmd = f"true queue-foreign-marker; touch {started}; while [ ! -f {release} ]; do sleep 0.05; done; echo done"
    s.prompt("1", f"run command {cmd}")
    s.expect(type="response", id="1", command="prompt", success=True)
    # Wait until the extension hook queues both the foreign steer and follow-up
    s.wait_for(lambda e: e.get("type") == "queue_update" and len(e.get("followUp", [])) == 1)
    # Now CyDo steers
    s.prompt("2", 'reply with "cydo-steer"')
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    # Release bash
    release.write_text("")
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")


def case_handled_command(s, root):
    # 1. Idle handled command
    s.prompt("1", "/ping idle")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.send(type="get_state", id="2")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.send(type="get_entries", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")

    # 2. Handled command during an active run
    started = root / "handled.started"
    release = root / "handled.release"
    cmd = f"touch {started}; while [ ! -f {release} ]; do sleep 0.05; done; echo done"
    s.prompt("4", f"run command {cmd}")
    s.expect(type="response", id="4", command="prompt", success=True)
    s.wait_for(lambda e: e.get("type") == "tool_execution_start" and e.get("toolName") == "bash")
    s.prompt("5", "/ping busy")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "5")
    s.send(type="get_state", id="6")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "6")
    s.send(type="get_entries", id="7")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "7")
    release.write_text("")
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="8")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "8")


def case_handled_awaited_run(s, _root):
    s.prompt("1", "/awaited")
    # The foreign run executes and settles BEFORE response(handled)
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.send(type="get_state", id="2")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.send(type="get_entries", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")


def case_custom_display(s, _root):
    # First create a normal user turn so journal is written, then emit custom messages
    s.prompt("1", 'reply with "before-custom"')
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="2")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.prompt("3", "/custom-display")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")
    s.send(type="get_state", id="4")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "4")
    s.send(type="get_entries", id="5")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "5")


def case_new_session(s, _root):
    s.send(type="get_state", id="1")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.prompt("2", 'reply with "initial-turn"')
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")
    s.prompt("4", "/replace")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "4")
    s.send(type="get_state", id="5")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "5")


def case_navigate_tree(s, _root):
    s.send(type="get_state", id="1")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.prompt("2", 'reply with "first-turn"')
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="3")
    resp3 = s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")
    leaf = resp3["data"]["leafId"]
    s.prompt("4", "/rewind-tree")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "4")
    s.send(type="get_state", id="5")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "5")
    s.send(type="get_entries", id="6", since=leaf)
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "6")


def case_extension_error(s, _root):
    s.prompt("1", "/boom")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.send(type="get_state", id="2")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.send(type="get_entries", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")


def case_custom_opener_fresh(s, _root):
    s.send(type="get_state", id="1")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1")
    s.prompt("2", "/custom-turn")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.send(type="get_state", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")
    s.send(type="get_entries", id="4")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "4")
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.send(type="get_entries", id="5")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "5")


def case_foreign_compaction(s, _root):
    for id in ("1", "2"):
        s.prompt(id, f'reply with "compaction-seed-{id}"')
        s.wait_for(lambda e: e.get("type") == "agent_settled")

    def compact(id, entries_id):
        s.prompt(id, "/compact-ext")
        s.wait_for(lambda e: e.get("type") == "compaction_start" and e.get("reason") == "manual")
        end = s.wait_for(lambda e: e.get("type") == "compaction_end")
        assert end["reason"] == "manual" and not end["aborted"] and end["result"], end
        s.send(type="get_entries", id=entries_id)
        s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == entries_id)

    compact("3", "4")
    s.prompt("5", 'reply with "next-compaction-seed"')
    s.wait_for(lambda e: e.get("type") == "agent_settled")
    s.prompt("6", "run command sleep 30")
    s.wait_for(lambda e: e.get("type") == "tool_execution_start" and e.get("toolName") == "bash")
    s.prompt("7", 'reply with "retained-steer"')
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "7")
    compact("8", "9")


def case_startup_foreign_queued(s, root):
    gate = root / "startup-foreign.release"
    s.prompt("1", 'reply with "cydo-first"')
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "1", desc="queued prompt reply")
    gate.write_text("")
    s.wait_for(lambda e: e.get("type") == "agent_settled", desc="agent_settled")
    s.send(type="get_entries", id="2")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "2")
    s.send(type="get_state", id="3")
    s.wait_for(lambda e: e.get("type") == "response" and e.get("id") == "3")


def main(pi, out_dir, *only):
    pi = str(Path(pi).absolute())
    out = Path(out_dir)
    assert subprocess.check_output([pi, "--version"], text=True).strip() == "1.8.0"
    mock = Path(__file__).resolve().parents[2] / "mock-api" / "server.mjs"
    with TemporaryDirectory() as temp:
        root = Path(temp)
        profile = root / "profile"
        profile.mkdir()
        (root / "full-profile-ext.mjs").write_text(EXTENSION)
        tls = root / "tls"
        tls.mkdir()
        ca_key, ca_cert = tls / "ca.key", tls / "ca.pem"
        leaf_key, leaf_csr, leaf_ext, leaf_cert = tls / "leaf.key", tls / "leaf.csr", tls / "leaf.ext", tls / "leaf.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=CyDo Pi recorder CA", "-keyout", str(ca_key), "-out", str(ca_cert)],
                       check=True, stderr=subprocess.DEVNULL)
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
                        "-subj", "/CN=localhost", "-keyout", str(leaf_key), "-out", str(leaf_csr)],
                       check=True, stderr=subprocess.DEVNULL)
        leaf_ext.write_text("subjectAltName=IP:127.0.0.1\n")
        subprocess.run(["openssl", "x509", "-req", "-days", "1", "-in", str(leaf_csr), "-extfile", str(leaf_ext),
                        "-CA", str(ca_cert), "-CAkey", str(ca_key), "-out", str(leaf_cert)],
                       check=True, stderr=subprocess.DEVNULL)
        env = dict(os.environ, HOME=temp, XDG_CONFIG_HOME=str(root / "config"),
                   PI_CODING_AGENT_DIR=str(profile), PI_OFFLINE="1", MOCK_API_PORT="0",
                   MOCK_PI_TLS_CERT=str(leaf_cert), MOCK_PI_TLS_KEY=str(leaf_key),
                   NODE_EXTRA_CA_CERTS=str(ca_cert))
        with subprocess.Popen(["node", str(mock)], cwd=root, env=env,
                              stdout=subprocess.PIPE, text=True) as server:
            try:
                for line in server.stdout:
                    if "Mock Pi API listening on https://127.0.0.1:9002" in line:
                        break
                else:
                    raise RuntimeError("The mock Pi provider did not start")

                for name, value in {
                    "models": {"providers": {"anthropic": {"baseUrl": "https://127.0.0.1:9002"}}},
                    "auth": {"anthropic": {"type": "api_key", "key": "test-key-mock"}},
                    "settings": {"defaultProvider": "anthropic", "defaultModel": "claude-sonnet-4-6"},
                }.items():
                    (profile / f"{name}.json").write_text(json.dumps(value))

                cases = [
                    ("rpc-foreign-steer", case_foreign_steer, False, None),
                    ("rpc-handled-command", case_handled_command, False, None),
                    ("rpc-handled-awaited-run", case_handled_awaited_run, False, None),
                    ("rpc-custom-display", case_custom_display, True, None),
                    ("rpc-new-session", case_new_session, False, None),
                    ("rpc-navigate-tree", case_navigate_tree, False, None),
                    ("rpc-extension-error", case_extension_error, False, None),
                    ("rpc-custom-opener-fresh", case_custom_opener_fresh, True, None),
                    ("rpc-foreign-compaction", case_foreign_compaction, False, None),
                    ("rpc-startup-foreign-queued", case_startup_foreign_queued, False,
                     {"STARTUP_FOREIGN_GATE": str(root / "startup-foreign.release")}),
                ]
                for stem, fn, save_journal, extra_env in cases:
                    if only and stem not in only:
                        continue
                    data, journals = run_case(pi, root, env, profile, stem, fn, extra_env)
                    (out / f"{stem}.ndjson").write_bytes(data)
                    if save_journal:
                        assert len(journals) == 1, f"Expected 1 journal for {stem}, got {journals}"
                        shutil.copyfile(journals[0], out / f"{stem}.session.jsonl")
                    print(f"Recorded {stem}.ndjson ({len(data.splitlines())} lines, {len(journals)} journals)", flush=True)
            finally:
                server.terminate()
                server.wait(timeout=10)


if __name__ == "__main__":
    main(*sys.argv[1:])
