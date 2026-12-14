import assert from "node:assert/strict";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";

const workspace = "/tmp/cydo-test-workspace";
const launcher = `${workspace}/draft-start-agent`;
const hold = `${launcher}.hold`;
const prompt = 'reply with "welcome-draft-start"';

function agentConfig(agentType: string, script: string) {
  writeFileSync(launcher, script, { mode: 0o755 });
  return `default_agent: ${agentType}
log_level: trace
workspaces:
  local:
    root: ${workspace}
agents:
  ${agentType}:
    driver: ${agentType}
    sandbox:
      env:
        CYDO_${agentType.toUpperCase()}_BIN: ${launcher}
`;
}

async function createAndSeal(client: HarnessClient, agentType: string) {
  // Welcome creates with a draft before sending the separate seal request.
  const correlation_id = crypto.randomUUID();
  client["send"]({
    type: "create_task",
    workspace: "local",
    project_path: workspace,
    entry_point: "agentic",
    agent_name: agentType,
    correlation_id,
    draft: prompt,
  });
  const { tid } = await client.waitFor("welcome draft created", () => {
    for (const frame of client.frames) {
      if (
        "type" in frame &&
        frame.type === "task_created" &&
        frame.correlation_id === correlation_id
      )
        return frame;
    }
  });
  const draft = await client.waitFor("initial composer", () => {
    const task = client.tasks.get(tid);
    return task?.serverDraft === prompt ? task : undefined;
  });
  assert.equal(draft.status, "pending");
  assert.equal(draft.inputState, "stopped");
  const item = client.seal(tid, draft.draftRev, prompt);
  return { tid, item };
}

function assertNoModelRequests() {
  for (const capture of [
    process.env.MOCK_ANTHROPIC_CAPTURE,
    process.env.MOCK_OPENAI_CAPTURE,
    process.env.MOCK_GEMINI_CAPTURE,
  ]) {
    assert.ok(capture, "Missing mock API request capture path");
    assert.equal(
      existsSync(capture) ? readFileSync(capture, "utf8") : "",
      "",
      `Unexpected model request in ${capture}`,
    );
  }
}

harnessTest(
  "welcome create + seal, then restart while starting: the prompt is back in the composer of a pending task, which gets no restart nudge and no mock API request",
  {
    cydoConfig(agentType) {
      const executable =
        process.env[`CYDO_${agentType.toUpperCase()}_BIN`] ?? agentType;
      return agentConfig(
        agentType,
        `#!/bin/sh
until [ ! -f "${hold}" ]; do sleep 0.05; done
exec '${executable.replaceAll("'", "'\\''")}' "$@"
`,
      );
    },
  },
  async ({ client, agentType, backend }) => {
    writeFileSync(hold, "");
    try {
      const { tid, item } = await createAndSeal(client, agentType);
      const starting = await client.waitFor(
        "sealed prompt waiting for startup",
        () => {
          const task = client.tasks.get(tid);
          return task?.inputState === "starting" && task.outbox[0]?.id === item
            ? task
            : undefined;
        },
      );
      assert.equal(starting.status, "pending");
      assert.equal(starting.serverDraft ?? "", "");
      assertNoModelRequests();

      client.disconnect();
      await backend.crash();
      rmSync(hold);
      const cursor = client.frames.length;
      await backend.start();
      await client.reconnect();
      const restored = await client.reloadHistory(tid);

      assert.equal(restored.status, "pending");
      assert.equal(restored.inputState, "stopped");
      assert.equal(restored.alive, false);
      assert.equal(restored.serverDraft, prompt);
      assert.deepEqual(restored.outbox, []);
      assert.ok(
        !client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_updated" &&
              frame.task.tid === tid &&
              (frame.task.alive || frame.task.input_state !== "stopped"),
          ),
        "A never-accepted task should stay stopped after restart",
      );
      assertNoModelRequests();
    } finally {
      rmSync(hold, { force: true });
    }
  },
);

harnessTest(
  "a launch failure keeps the draft pending with its text and error",
  {
    cydoConfig: (agentType) =>
      agentConfig(agentType, "#!/nonexistent/draft-start-agent-interpreter\n"),
  },
  async ({ client, agentType }) => {
    const { tid } = await createAndSeal(client, agentType);
    await client.waitFor("launch failure returns the prompt", () => {
      const task = client.tasks.get(tid);
      return task?.error && task.serverDraft === prompt;
    });

    const failed = await client.reloadHistory(tid);
    assert.equal(failed.status, "pending");
    assert.equal(failed.inputState, "stopped");
    assert.equal(failed.alive, false);
    assert.equal(failed.serverDraft, prompt);
    assert.deepEqual(failed.outbox, []);
    assert.ok(failed.error);
    assertNoModelRequests();
  },
);
