import assert from "node:assert/strict";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import type { TaskState } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { historyPathForTask } from "../lib/history";

const skillCommand = "/skill:probe args";
const skillBody = "Pi harness expanded skill body sentinel";
const rewriteSubject = "Pi rewrote a CyDo message";

function transcript(task: TaskState) {
  return task.messages.flatMap((message) => {
    if (message.type === "user" && !message.ackState && !message.removed)
      return [
        { role: "user", text: canonicalUserTextFromDisplayMessage(message) },
      ];
    if (message.type !== "assistant") return [];
    const text = (message.blockIds ?? [])
      .map((id) => task.blocks.get(id))
      .flatMap((block) => (block?.type === "text" ? [block.text] : []))
      .join("");
    return text ? [{ role: "assistant", text }] : [];
  });
}

async function waitForReply(client: HarnessClient, tid: number, reply: string) {
  await client.waitForTurnIdle(tid, (task) =>
    transcript(task).some(
      ({ role, text }) => role === "assistant" && text === reply
    )
  );
}

async function waitForRewriteExit(
  client: HarnessClient,
  tid: number,
  cursor: number
) {
  const exitIndex = await client.waitFor("Pi session closes after rewriting the prompt", () => {
    const index = client.frames.findIndex(
      (frame, index) =>
        index >= cursor &&
        "type" in frame &&
        frame.type === "task_updated" &&
        frame.task.tid === tid &&
        !frame.task.alive
    );
    return index >= 0 ? index : undefined;
  });
  const reload = await client.waitFor("Pi reloads history after the rewrite exit", () =>
    client.frames.slice(exitIndex + 1).some(
      (frame) => "type" in frame && frame.type === "task_history_end" && frame.tid === tid
    ) && client.tasks.get(tid)
  );
  const diagnostics = reload.messages.filter(
    (message) =>
      message.type === "diagnostic" && message.diagnostic?.subject === rewriteSubject
  );
  assert.equal(diagnostics.length, 1, rewriteSubject);
  assert.equal(diagnostics[0]?.diagnostic?.severity, "error");
  assert.deepEqual(diagnostics[0]?.content, [{
    type: "text",
    text: "Pi rewrote this message (a /skill: or prompt-template command, or an extension input hook). CyDo can't track rewritten messages yet; see docs/PI.md.",
  }]);
}

// Pi advertises installed skills to the model through its system prompt.
harnessTest(
  "Pi advertises installed skills",
  { only: ["pi"], because: "Exercises stock Pi's skill catalog." },
  async ({ client }) => {
    const prompt = 'reply with "catalog-confirmed"';
    const tid = await client.createTask("pi", prompt);
    await waitForReply(client, tid, "catalog-confirmed");
    const path = process.env.MOCK_ANTHROPIC_CAPTURE;
    assert.ok(path, "MOCK_ANTHROPIC_CAPTURE is unset");
    const requests: {
      userText: string | null;
      systemText: string[];
      stream: boolean;
    }[] = readFileSync(path, "utf8")
      .trimEnd()
      .split("\n")
      .map((line) => JSON.parse(line));
    const request = requests.find(
      ({ userText, stream }) => stream && userText?.includes(prompt)
    );
    assert.ok(request, "Expected the Pi turn in the provider capture");
    assert.match(
      request.systemText.join("\n"),
      /Pi harness skill catalog sentinel/
    );
  }
);

// Pi journals a rewritten opener before CyDo shuts down its RPC session.
harnessTest(
  "Pi resumes a rewritten first prompt",
  {
    only: ["pi"],
    because:
      "Exercises stock Pi's skill expansion and first journal registration.",
  },
  async ({ client, backend }) => {
    // All configured entry points wrap the first prompt. Create a draft and
    // remove its test-only type to use the existing raw-message fallback.
    const configDir = join(backend.wsDir, ".cydo");
    mkdirSync(configDir, { recursive: true });
    const types = join(configDir, "task-types.yaml");
    writeFileSync(
      types,
      `user_entry_points:
  skill-test:
    description: Pi skill test draft
    prompt_template: prompts/blank.md
task_types:
  skill-test:
    model_class: large
    output_type: []
`
    );
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    const tid = await client.createTask(
      "pi",
      undefined,
      "skill-test"
    );
    unlinkSync(types);
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await client.reloadHistory(tid);

    const cursor = client.frames.length;
    const correlation = client.sendMessage(tid, skillCommand);
    await waitForRewriteExit(client, tid, cursor);
    const receipts = client.rawFrames
      .map((raw) => raw as { type?: string; correlation_id?: string; agent_acked?: boolean })
      .filter((frame) => frame.correlation_id === correlation);
    assert.ok(receipts.some((frame) => frame.agent_acked === true));
    assert.ok(!receipts.some((frame) => frame.type === "cydo/submission_rejected"));
    const journal = historyPathForTask(tid);

    const prompt = 'reply with "resumed-opener"';
    await client.reloadHistory(tid);
    client.sendMessage(tid, prompt);
    await waitForReply(client, tid, "resumed-opener");
    assert.equal(historyPathForTask(tid), journal);
    const rows = transcript(await client.reloadHistory(tid));
    const expanded = rows.findIndex(
      ({ role, text }) => role === "user" && text.includes(skillBody)
    );
    assert.ok(expanded >= 0, "The expanded first prompt is in history");
    const resumed = rows.findIndex(
      ({ role, text }, index) =>
        index > expanded && role === "user" && text === prompt
    );
    assert.ok(resumed > expanded, "The resume prompt follows the expansion");
    assert.ok(
      rows.slice(resumed + 1).some(
        ({ role, text }) => role === "assistant" && text === "resumed-opener"
      ),
      "The assistant replies to the resume prompt"
    );
  }
);

// Pi expands a steer before reporting it in its RPC queue.
harnessTest(
  "Pi rejects a rewritten steer",
  {
    only: ["pi"],
    because: "Exercises stock Pi's rewriting of an in-flight steer.",
  },
  async ({ client, backend }) => {
    const started = join(backend.wsDir, "skill-test-bash.started");
    const release = join(backend.wsDir, "skill-test-bash.release");
    const command = `touch ${started}; while [ ! -f ${release} ]; do sleep 0.1; done`;
    const tid = await client.createTask(
      "pi",
      `run command ${command}`,
      "direct"
    );
    try {
      await client.waitFor(
        "Pi is running Bash",
        () => existsSync(started) && client.tasks.get(tid)?.turnWorking === true
      );
      const cursor = client.frames.length;
      const correlation = client.sendMessage(tid, skillCommand, [], {
        expectRejection: true,
      });
      await client.waitFor("rewritten steer is rejected", () =>
        client.rawFrames.some((raw) => {
          const frame = raw as { type?: string; correlation_id?: string };
          return (
            frame.type === "cydo/submission_rejected" &&
            frame.correlation_id === correlation
          );
        })
      );
      await waitForRewriteExit(client, tid, cursor);
      assert.ok(
        !client.rawFrames.some((raw) => {
          const frame = raw as {
            correlation_id?: string;
            agent_acked?: boolean;
          };
          return (
            frame.correlation_id === correlation && frame.agent_acked === true
          );
        })
      );

    } finally {
      writeFileSync(release, "");
    }
  }
);
