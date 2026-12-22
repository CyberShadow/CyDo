import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

const wrapper = "/tmp/cydo-test-workspace/copilot-startup-wrapper";

// Copilot titles wait for the most recently started SDK to initialize.
harnessTest(
  "generates a title after the originating task exits",
  {
    only: ["copilot"],
    because: "Copilot defers title startup while the latest SDK initializes",
    backendEnv: { CYDO_COPILOT_BIN: wrapper },
  },
  async ({ client, agentType, backend }) => {
    const executable = (name: string) =>
      execFileSync("sh", ["-c", 'command -v "$1"', "sh", name], {
        encoding: "utf8",
      }).trim();
    const firstGate = join(backend.wsDir, "hold-first-sdk");
    const secondGate = join(backend.wsDir, "hold-second-sdk");
    writeFileSync(firstGate, "");
    writeFileSync(secondGate, "");
    writeFileSync(
      wrapper,
      `#!${executable("bash")}
if [[ "$1" == --headless ]]; then
  for gate in '${firstGate}' '${secondGate}'; do
    if [[ -f "$gate" && ! -f "$gate.ready" ]]; then
      '${process.execPath}' -e '
        const { existsSync, watch, writeFileSync } = require("node:fs");
        const { dirname } = require("node:path");
        const gate = process.argv[1];
        const release = () => { if (!existsSync(gate)) watcher.close(); };
        const watcher = watch(dirname(gate), release);
        writeFileSync(gate + ".ready", "");
        release();
      ' "$gate"
      break
    fi
  done
fi
exec '${executable("copilot")}' "$@"
`,
      { mode: 0o700 },
    );

    const title = "Delayed Copilot Title";
    const first = client.createTask(agentType, `reply with "${title}"`);
    await client.waitFor("first Copilot SDK held", () =>
      existsSync(firstGate + ".ready"),
    );

    const second = client.createTask(agentType, 'reply with "Second task ready"');
    await client.waitFor("second Copilot SDK held", () =>
      existsSync(secondGate + ".ready"),
    );

    unlinkSync(firstGate);
    const tid = await first;
    await client.waitForTurnIdle(tid, (task) => task.status === "alive");
    await endTask(client, tid);
    await client.waitFor("first Copilot process exit", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "process/exit",
      ),
    );
    assert.notEqual(client.tasks.get(tid)?.title, title);

    unlinkSync(secondGate);
    await second;
    await client.waitFor("generated title for the ended task", () => {
      for (const frame of client.frames) {
        if (
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "process/stderr"
        )
          assert.doesNotMatch(frame.event.text, /failed to generate title/i);
      }
      return client.tasks.get(tid)?.title === title;
    });
  },
);
