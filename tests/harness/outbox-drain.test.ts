import assert from "node:assert/strict";
import { rmSync, writeFileSync } from "node:fs";
import { HarnessClient } from "../../web/src/headless/client";
import type { TaskState } from "../../web/src/types";
import { type AgentType, waitsForCydoCalls } from "../lib/agent";
import { sendWhileBackendStopped } from "../lib/backend-commands";
import { blockedCommand } from "../lib/blocked-command";
import { waitForOutcome } from "../lib/cydo-outcome";
import { harnessTest } from "../lib/harness";
import { requestPrompts } from "../lib/outbox-requests";

const workspace = "/tmp/cydo-test-workspace";
const launcher = `${workspace}/outbox-agent`;
const hold = `${launcher}.hold`;

function agentConfig(agentType: AgentType, script: string) {
  writeFileSync(launcher, script, { mode: 0o755 });
  return `default_agent: ${agentType}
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

const gatedStartup = {
  cydoConfig(agentType: AgentType) {
    const executable =
      process.env[`CYDO_${agentType.toUpperCase()}_BIN`] ?? agentType;
    // Pause before handing off to the real CLI so readiness cannot race seals.
    return agentConfig(
      agentType,
      `#!/bin/sh
until [ ! -f "${hold}" ]; do sleep 0.05; done
exec '${executable.replaceAll("'", "'\\''")}' "$@"
`,
    );
  },
};

async function seal(client: HarnessClient, tid: number, text: string) {
  const item = client.seal(tid, client.tasks.get(tid)!.draftRev, text);
  await client.waitFor(`seal ${text} committed`, () =>
    client.frames.some(
      (frame) =>
        "type" in frame &&
        frame.type === "draft_updated" &&
        frame.tid === tid &&
        frame.op === "seal" &&
        frame.outbox?.some(({ id }) => id === item),
    ),
  );
  return item;
}

async function waitForReply(client: HarnessClient, tid: number, reply: string) {
  await client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

function waitForStopped(client: HarnessClient, tid: number) {
  return client.waitFor("task is stopped", () => {
    const task = client.tasks.get(tid);
    return task?.inputState === "stopped" && !task.alive ? task : undefined;
  });
}

function waitForStarting(client: HarnessClient, tid: number) {
  return client.waitFor(
    "agent is starting",
    () => client.tasks.get(tid)?.inputState === "starting",
  );
}

harnessTest(
  "a sealed message to a stopped task starts it and reaches the agent once",
  {},
  async ({ client, agentType }) => {
    const first = 'reply with "outbox-bootstrap"';
    const prompt = 'reply with "outbox-resumed"';
    const requests = requestPrompts(agentType, first, prompt);
    const tid = await client.createTask(agentType);
    await seal(client, tid, first);
    await waitForReply(client, tid, "outbox-bootstrap");
    client.closeStdin(tid);
    await waitForStopped(client, tid);

    await seal(client, tid, prompt);
    await waitForReply(client, tid, "outbox-resumed");
    assert.deepEqual(client.tasks.get(tid)?.outbox, []);
    assert.deepEqual(requests(), [first, prompt]);
  },
);

harnessTest(
  "three items sealed during startup reach the agent in order, each once",
  gatedStartup,
  async ({ client, agentType }) => {
    const prompts = ["first", "second", "third"].map(
      (label) => `reply with "outbox-${label}"`,
    );
    const requests = requestPrompts(agentType, ...prompts);
    const tid = await client.createTask(agentType);
    writeFileSync(hold, "");
    try {
      const first = await seal(client, tid, prompts[0]!);
      await waitForStarting(client, tid);
      const second = await seal(client, tid, prompts[1]!);
      const third = await seal(client, tid, prompts[2]!);
      assert.deepEqual(
        client.tasks.get(tid)?.outbox.map(({ id }) => id),
        [first, second, third],
      );
      assert.deepEqual(requests(), []);
    } finally {
      rmSync(hold);
    }

    await client.waitFor(
      "three prompts reach the API",
      () => requests().length >= 3,
    );
    await client.waitForTurnIdle(tid, (task) => task.outbox.length === 0);
    assert.deepEqual(requests(), prompts);
  },
);

const headlessBurst = {
  only: ["codex", "pi", "agy"],
  because: "Covers headless bursts across the three steering transports",
} satisfies Parameters<typeof harnessTest>[1];

function burstPrompts(attempt: number) {
  return Array.from(
    { length: 7 },
    (_, index) => `reply with "outbox-headless-${attempt}-${index}"`,
  );
}

async function saveBurstComposer(client: HarnessClient, tid: number) {
  const draft = "Keep this composer text during the burst";
  client.saveDraft(tid, draft);
  await client.waitFor(
    "composer is saved",
    () => client.tasks.get(tid)?.serverDraft === draft,
  );
}

function hasBurstReceipts(task: TaskState, ids: string[]) {
  return (
    task.outbox.length === 0 &&
    ids.every((id) => task.messages.some((message) => message.nonce === id))
  );
}

// Codex and Pi exercise headless bursts across the two steering transports.
harnessTest(
  "a headless burst during startup reaches the provider once in invocation order",
  {
    ...gatedStartup,
    only: ["codex", "pi"],
    because: "Covers startup bursts on Codex and Pi",
  },
  async ({ client, agentType }) => {
    // Repeat the burst because conflicting draft writes can win in either order.
    for (let attempt = 0; attempt < 8; ++attempt) {
      const prompts = burstPrompts(attempt);
      const requests = requestPrompts(agentType, ...prompts);
      const tid = await client.createTask(agentType);
      await saveBurstComposer(client, tid);

      let ids: string[];
      writeFileSync(hold, "");
      try {
        ids = prompts.map((prompt) => client.sendMessage(tid, prompt));
        await client.waitFor(
          "the startup burst is queued",
          () => client.tasks.get(tid)?.outbox.length === prompts.length,
        );
        assert.deepEqual(requests(), []);
      } finally {
        rmSync(hold);
      }

      await client.waitForTurnIdle(tid, (task) => hasBurstReceipts(task, ids));
      assert.deepEqual(requests(), prompts);
    }
  },
);

// Codex, Pi, and Antigravity accept the burst while the tool is blocked.
harnessTest(
  "a headless burst on a running session reaches the provider once in invocation order",
  headlessBurst,
  async ({ client, agentType, backend }) => {
    for (let attempt = 0; attempt < 8; ++attempt) {
      const prompts = burstPrompts(attempt);
      const gate = blockedCommand(backend.wsDir, "outbox-headless");
      const requests = requestPrompts(agentType, ...prompts);
      const tid = await client.createTask(agentType, gate.prompt);
      try {
        await gate.waitForStart(client);
        await saveBurstComposer(client, tid);

        const ids = prompts.map((prompt) => client.sendMessage(tid, prompt));
        await client.waitFor("the running session accepts the burst", () => {
          const task = client.tasks.get(tid);
          return task && hasBurstReceipts(task, ids);
        });
      } finally {
        gate.release();
      }

      await client.waitForTurnIdle(tid);
      assert.deepEqual(requests(), prompts);
    }
  },
);

harnessTest(
  "a recalled queued item returns to the composer and never reaches the agent",
  gatedStartup,
  async ({ client, agentType }) => {
    const first = 'reply with "outbox-survivor"';
    const recalled = 'reply with "outbox-recalled"';
    const requests = requestPrompts(agentType, first, recalled);
    const tid = await client.createTask(agentType);
    writeFileSync(hold, "");
    try {
      const survivor = await seal(client, tid, first);
      await waitForStarting(client, tid);
      const item = await seal(client, tid, recalled);
      client.recall(tid, item);
      const task = await client.waitFor("recalled text in composer", () => {
        const task = client.tasks.get(tid);
        return task?.serverDraft === recalled ? task : undefined;
      });
      assert.deepEqual(
        task.outbox.map(({ id }) => id),
        [survivor],
      );
    } finally {
      rmSync(hold);
    }

    await waitForReply(client, tid, "outbox-survivor");
    assert.equal(client.tasks.get(tid)?.serverDraft, recalled);
    assert.deepEqual(requests(), [first]);
  },
);

harnessTest(
  "a launch failure returns the item to the draft's composer and leaves the task pending",
  {
    cydoConfig: (agentType) =>
      agentConfig(agentType, "#!/nonexistent/outbox-agent-interpreter\n"),
  },
  async ({ client, agentType }) => {
    const prompt = 'reply with "outbox-launch-failure"';
    const requests = requestPrompts(agentType, prompt);
    const tid = await client.createTask(agentType);
    await seal(client, tid, prompt);
    await client.waitFor("returned composer and launch error", () => {
      const task = client.tasks.get(tid);
      return task?.serverDraft === prompt && task.error;
    });
    const task = await client.reloadHistory(tid);
    assert.equal(task.status, "pending");
    assert.equal(task.inputState, "stopped");
    assert.equal(task.serverDraft, prompt);
    assert.ok(task.error);
    assert.deepEqual(task.outbox, []);
    assert.deepEqual(requests(), []);
  },
);

harnessTest(
  "End with queued items returns them",
  gatedStartup,
  async ({ client, agentType }) => {
    const first = 'reply with "outbox-end-first"';
    const second = 'reply with "outbox-end-second"';
    const requests = requestPrompts(agentType, first, second);
    const tid = await client.createTask(agentType);
    writeFileSync(hold, "");
    try {
      await seal(client, tid, first);
      await waitForStarting(client, tid);
      await seal(client, tid, second);
      client.closeStdin(tid);
      await client.waitFor(
        "End returns both items in seal order",
        () => client.tasks.get(tid)?.serverDraft === `${first}\n\n${second}`,
      );
    } finally {
      rmSync(hold);
    }

    const task = await waitForStopped(client, tid);
    assert.equal(task.serverDraft, `${first}\n\n${second}`);
    assert.deepEqual(task.outbox, []);
    assert.deepEqual(requests(), []);
  },
);

// Copilot queues submissions until the turn ends.
harnessTest(
  "an item sealed during a turn is written after the turn ends",
  {
    only: ["copilot"],
    because: "Copilot holds items until the turn ends",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "outbox-busy");
    const prompt = 'reply with "outbox-after-turn"';
    const requests = requestPrompts(agentType, gate.prompt, prompt);
    const tid = await client.createTask(agentType);
    const cursor = client.frames.length;
    let item: string;
    try {
      await seal(client, tid, gate.prompt);
      await gate.waitForStart(client);
      await client.waitFor(
        "task is busy",
        () => client.tasks.get(tid)?.inputState === "busy",
      );
      item = await seal(client, tid, prompt);
      assert.deepEqual(
        client.tasks.get(tid)?.outbox.map(({ id }) => id),
        [item],
      );
      assert.deepEqual(requests(), [gate.prompt]);
    } finally {
      gate.release();
    }

    await waitForReply(client, tid, "outbox-after-turn");
    const frames = client.frames.slice(cursor);
    const turnEnd = frames.findIndex(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "turn/result",
    );
    const followupDrain = frames.findIndex(
      (frame) =>
        "type" in frame &&
        frame.type === "draft_updated" &&
        frame.tid === tid &&
        frame.op === "drain" &&
        frame.outbox?.some(
          ({ id, state }) => id === item && state === "sending",
        ),
    );
    assert.ok(turnEnd >= 0 && followupDrain > turnEnd);
    assert.deepEqual(client.tasks.get(tid)?.outbox, []);
    assert.deepEqual(requests(), [gate.prompt, prompt]);
  },
);

// Copilot keeps both follow-ups queued during the tool turn.
harnessTest(
  "one End during a busy turn returns both queued items without delivering them",
  {
    only: ["copilot"],
    because: "Copilot keeps both items queued while the tool runs",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "outbox-busy-end");
    const first = 'reply with "outbox-end-first"';
    const second = 'reply with "outbox-end-second"';
    const requests = requestPrompts(agentType, gate.prompt, first, second);
    const tid = await client.createTask(agentType);
    let cursor = 0;
    try {
      await seal(client, tid, gate.prompt);
      await gate.waitForStart(client);
      const ids = [
        await seal(client, tid, first),
        await seal(client, tid, second),
      ];
      assert.deepEqual(
        client.tasks.get(tid)?.outbox.map(({ id }) => id),
        ids,
      );
      cursor = client.frames.length;
      client.closeStdin(tid);
      await client.waitFor(
        "End returns the backlog while the tool is held",
        () =>
          client.frames
            .slice(cursor)
            .some(
              (frame) =>
                "type" in frame &&
                frame.type === "draft_updated" &&
                frame.tid === tid &&
                frame.op === "return" &&
                frame.reason ===
                  "The task was stopped before the message was sent" &&
                frame.text === `${first}\n\n${second}`,
            ),
      );
    } finally {
      gate.release();
    }

    await waitForStopped(client, tid);
    assert.deepEqual(requests(), [gate.prompt]);
    assert.deepEqual(client.tasks.get(tid)?.outbox, []);
    assert.ok(
      !client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "drain",
        ),
    );
  },
);

// Codex does not advertise delivery of image attachments.
harnessTest(
  "an unsupported sealed image returns to the composer with its text",
  {
    only: ["codex"],
    because: "Codex declines image attachments",
  },
  async ({ client, agentType }) => {
    const data =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==";
    const tid = await client.createTask(agentType);
    const { image } = await client.uploadDraftImage(
      tid,
      crypto.randomUUID(),
      "photo.png",
      "image/png",
      Uint8Array.from(Buffer.from(data, "base64")),
    );
    const prompt = 'reply with "outbox-image"';
    const requests = requestPrompts(agentType, prompt);
    const cursor = client.frames.length;
    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [image.id]);
    const result = await client.waitFor(
      "image and text return together",
      () => {
        const task = client.tasks.get(tid);
        return task?.serverDraft === prompt &&
          task.serverDraftImages.images.length
          ? task
          : undefined;
      },
    );
    assert.deepEqual(result.serverDraftImages.images, [image]);
    assert.deepEqual(result.outbox, []);
    await client.waitFor(
      "Codex image refusal in the task projection",
      () =>
        client.tasks.get(tid)?.imageInputUnavailable ===
        "This agent does not support image attachments",
    );
    assert.deepEqual(requests(), []);
    assert.ok(
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "return" &&
            frame.reason === undefined,
        ),
    );
  },
);

// Codex declines image attachments, giving a deterministic outbox return.
harnessTest(
  "a headless send rejects when its sealed item returns",
  {
    only: ["codex"],
    because: "Codex declines image attachments",
  },
  async ({ client, agentType }) => {
    const prompt = 'reply with "outbox-rejected-send"';
    const requests = requestPrompts(agentType, prompt);
    const tid = await client.createTask(agentType);
    // Keep the runner's client healthy while the sender observes the rejection.
    const sender = new HarnessClient();
    try {
      await sender.waitForTaskList();
      const data =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==";
      const { image } = await sender.uploadDraftImage(
        tid,
        crypto.randomUUID(),
        "photo.png",
        "image/png",
        Uint8Array.from(Buffer.from(data, "base64")),
      );
      await sender.waitFor("uploaded image in the composer", () =>
        sender.tasks
          .get(tid)
          ?.serverDraftImages.images.some(({ id }) => id === image.id) ?? false,
      );
      const cursor = sender.frames.length;
      sender.sendMessage(tid, prompt, [{ type: "draft_image", id: image.id }]);
      // Without fast rejection this wait resolves on the return itself.
      await assert.rejects(
        sender.waitFor("the sent item returns", () =>
          sender.frames.slice(cursor).some(
            (frame) =>
              "type" in frame &&
              frame.type === "draft_updated" &&
              frame.tid === tid &&
              frame.op === "return" &&
              frame.prefix === prompt,
          ),
        ),
        { message: "This agent does not support image attachments" },
      );
    } finally {
      sender.close();
    }
    assert.deepEqual(requests(), []);
  },
);

harnessTest(
  "subtree Kill returns a pending seal on a stopped child",
  {},
  async ({ client, agentType, backend }) => {
    const parent = await client.createTask(
      agentType,
      'call task research reply with "outbox-child-initial"',
    );
    const child = await client.waitFor("workflow child exists", () =>
      [...client.tasks.values()].find((task) => task.parentTid === parent),
    );
    const childTid = child.tid;
    assert.ok(childTid !== null);
    if (waitsForCydoCalls(agentType))
      await client.waitForTurnIdle(parent, (task) =>
        [...task.blocks.values()].some(
          (block) =>
            block.type === "tool_use" &&
            block.result &&
            JSON.stringify(block.result).includes("outbox-child-initial"),
        ),
      );
    else {
      await waitForOutcome(client, agentType, parent, "cydo:Task", {
        status: "success",
        summary: "outbox-child-initial",
      });
      await client.waitForTurnIdle(parent);
    }
    if (client.tasks.get(childTid)?.alive) client.closeStdin(childTid);
    const stopped = await waitForStopped(client, childTid);
    const gate = blockedCommand(backend.wsDir, "outbox-subtree-kill");
    const prompt = 'reply with "outbox-killed-child-must-not-reopen"';
    const requests = requestPrompts(agentType, prompt);
    try {
      await seal(client, parent, gate.prompt);
      await gate.waitForStart(client);
      assert.equal(client.tasks.get(parent)?.canKill, true);
      const cursor = client.frames.length;
      const item = await sendWhileBackendStopped(client, backend.pid, () => {
        const id = client.seal(childTid, stopped.draftRev, prompt);
        client.killTask(parent, "subtree");
        return id;
      });
      await client.waitFor("parent killed", () => {
        const task = client.tasks.get(parent);
        return task?.status === "failed" && !task.alive;
      });
      const outcome = await client.waitFor("child seal settles", () =>
        client.frames
          .slice(cursor)
          .find(
            (frame) =>
              "type" in frame &&
              frame.type === "draft_updated" &&
              frame.tid === childTid &&
              (frame.op === "return" ||
                (frame.op === "drain" &&
                  frame.outbox?.some(({ id }) => id === item))),
          ),
      );
      assert.ok("op" in outcome);
      assert.equal(outcome.op, "return");
      const reloaded = await client.reloadHistory(childTid);
      assert.equal(reloaded.serverDraft, prompt);
      assert.equal(reloaded.inputState, "stopped");
      assert.deepEqual(reloaded.outbox, []);
      assert.ok(
        !client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
              frame.task.tid === childTid &&
              (frame.task.alive || (frame.type === "task_updated" && frame.details.input_state === "starting")),
          ),
        "subtree Kill allowed the child to restart",
      );
      assert.deepEqual(requests(), []);
    } finally {
      gate.release();
    }
  },
);

harnessTest(
  "task Kill returns a pending seal on a stopped task",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType);
    await seal(client, tid, 'reply with "outbox-before-task-kill"');
    await waitForReply(client, tid, "outbox-before-task-kill");
    client.closeStdin(tid);
    const stopped = await waitForStopped(client, tid);

    const prompt = 'reply with "outbox-task-kill-must-not-reopen"';
    const requests = requestPrompts(agentType, prompt);
    const cursor = client.frames.length;
    const refusal = client.expectServerError(
      tid,
      "This task does not support kill",
    );
    const item = await sendWhileBackendStopped(client, backend.pid, () => {
      const id = client.seal(tid, stopped.draftRev, prompt);
      client.killTask(tid, "task");
      return id;
    });
    await refusal;
    const outcome = await client.waitFor("seal returns or drains", () =>
      client.frames
        .slice(cursor)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            (frame.op === "return" ||
              (frame.op === "drain" &&
                frame.outbox?.some(({ id }) => id === item))),
        ),
    );
    assert.ok("op" in outcome);
    assert.equal(outcome.op, "return");
    const reloaded = await client.reloadHistory(tid);
    assert.equal(reloaded.serverDraft, prompt);
    assert.equal(reloaded.inputState, "stopped");
    assert.deepEqual(reloaded.outbox, []);
    assert.ok(
      !client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            (frame.task.alive || (frame.type === "task_updated" && frame.details.input_state === "starting")),
        ),
      "task Kill allowed the task to restart",
    );
    assert.deepEqual(requests(), []);
  },
);
