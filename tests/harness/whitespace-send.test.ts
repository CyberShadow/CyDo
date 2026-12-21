import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import {
  claudeHasEnqueued,
  defaultBackendDbPath,
  queryLiveBackendDb,
} from "../lib/history";
import { rawSource } from "../lib/raw-source";
import { assistantText } from "../lib/rendered-fixtures";
import {
  confirmConversationUndo,
  previewUndo,
  taskFrames,
  waitForUserHistoryAnchor,
} from "./history-actions";

const blank = "  \n ";
const padded = "  hello  \n";

async function seed(client: HarnessClient, agent: string) {
  const tid = await client.createTask(agent, 'reply with "whitespace-seed"');
  await client.waitForTurnIdle(tid, (task) =>
    task.messages.some((row) => row.type === "result"),
  );
  return tid;
}

function submissionRows(client: HarnessClient, tid: number, item: string) {
  return client.tasks
    .get(tid)!
    .messages.filter(
      (row) => row.type === "user" && row.correlationId === item,
    );
}

async function expectConfirmed(
  client: HarnessClient,
  tid: number,
  item: string,
  text?: string,
) {
  await client.waitFor(`submission ${item} confirms`, () => {
    const [row] = submissionRows(client, tid, item);
    return row && !row.pending && !row.isProvisional;
  });
  const rows = submissionRows(client, tid, item);
  assert.equal(rows.length, 1);
  if (text !== undefined)
    assert.equal(canonicalUserTextFromDisplayMessage(rows[0]!), text);
}

async function expectSuccessfulTurn(
  client: HarnessClient,
  tid: number,
  cursor: number,
) {
  const result = await client.waitFor("new turn result", () =>
    taskFrames(client, tid, cursor)
      .flatMap((frame) =>
        "event" in frame && frame.event.type === "turn/result"
          ? [frame.event]
          : [],
      )
      .at(-1),
  );
  await client.waitForTurnIdle(tid);
  assert.ok(!result.is_error);
}

function expectNoReturn(client: HarnessClient, tid: number, cursor: number) {
  assert.ok(
    !taskFrames(client, tid, cursor).some(
      (frame) =>
        "type" in frame &&
        frame.type === "draft_updated" &&
        frame.op === "return",
    ),
  );
}

async function fenceClaudeCompletion(client: HarnessClient, tid: number) {
  // Claude completes earlier commands before replying to this subsequent prompt.
  const marker = "whitespace-completion-fence";
  const prompt = `reply with "${marker}"`;
  const item = client.sendMessage(tid, prompt);
  await expectConfirmed(client, tid, item, prompt);
  await expect(
    assistantText(await taskView(client, tid), marker),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
}

function expectNotCancelled(
  client: HarnessClient,
  tid: number,
  item: string,
  cursor: number,
) {
  assert.ok(
    !taskFrames(client, tid, cursor).some(
      (frame) =>
        "event" in frame &&
        frame.event.type === "user_message/consumed" &&
        frame.event.consumed_as === "cancelled" &&
        frame.event.correlation_id === item,
    ),
    `admitted submission ${item} was cancelled after completion`,
  );
}

async function expectRefused(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  item: string,
  expectedDraft: string,
  cursor: number,
) {
  const cancellation = await client.waitFor(
    "Claude cancels the refused submission",
    () =>
      taskFrames(client, tid, cursor).find(
        (frame) =>
          "event" in frame &&
          frame.event.type === "user_message/consumed" &&
          frame.event.consumed_as === "cancelled" &&
          frame.event.correlation_id === item,
      ),
  );
  assert.ok(
    "event" in cancellation &&
      cancellation.event.type === "user_message/consumed",
  );
  assert.equal(typeof cancellation.seq, "number");
  const source = (await rawSource(backend, tid, cancellation.seq!)) as {
    type?: string;
    state?: string;
    command_uuid?: string;
  };
  assert.equal(source.type, "command_lifecycle");
  assert.equal(source.state, "completed");
  assert.equal(source.command_uuid, cancellation.event.uuid);
  const diagnostic = await client.waitFor(
    "CyDo explains the returned message",
    () =>
      client.tasks
        .get(tid)
        ?.messages.find(
          (row) =>
            row.type === "diagnostic" &&
            row.diagnostic?.subject === "Message returned to the composer" &&
            row.content?.[0]?.text ===
              "Claude Code finished the command without adding the message to the conversation" &&
            typeof row.seq === "number" &&
            row.seq > cancellation.seq!,
        ),
  );
  assert.ok(diagnostic.rawSource);
  assert.ok(typeof diagnostic.seq === "number");
  assert.deepEqual(await rawSource(backend, tid, diagnostic.seq), source);
  await client.waitFor("refused text is restored to the server draft", () =>
    taskFrames(client, tid, cursor).some(
      (frame) =>
        "type" in frame &&
        frame.type === "draft_updated" &&
        frame.op === "return" &&
        frame.text === expectedDraft,
    ),
  );
  assert.deepEqual(submissionRows(client, tid, item), []);
}

harnessTest(
  "confirms a padded follow-up verbatim",
  {},
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const cursor = client.frames.length;
    const item = client.sendMessage(tid, padded);
    await expectSuccessfulTurn(client, tid, cursor);
    if (agentType === "claude") await fenceClaudeCompletion(client, tid);
    expectNotCancelled(client, tid, item, cursor);
    await expectConfirmed(client, tid, item, padded);
    expectNoReturn(client, tid, cursor);
  },
);

// Claude finishes whitespace-only follow-ups without admitting them.
harnessTest(
  "confirms a whitespace-only follow-up verbatim",
  {
    except: ["claude"],
    because: "These harnesses admit whitespace-only follow-ups",
  },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const cursor = client.frames.length;
    await expectConfirmed(client, tid, client.sendMessage(tid, blank), blank);
    await expectSuccessfulTurn(client, tid, cursor);
    expectNoReturn(client, tid, cursor);
  },
);

harnessTest(
  "accepts a whitespace-only first send on a typed task",
  {},
  async ({ client, agentType }) => {
    const cursor = client.frames.length;
    const tid = await client.createTask(agentType, blank, "agentic");
    const firstItem = taskFrames(client, tid, cursor).flatMap((frame) =>
      "type" in frame && frame.type === "draft_updated" && frame.op === "seal"
        ? (frame.outbox ?? [])
        : [],
    );
    assert.equal(firstItem.length, 1);
    const item = firstItem[0]!.id;
    await expectSuccessfulTurn(client, tid, cursor);
    const [stored] = queryLiveBackendDb<{ description: string; title: string }>(
      defaultBackendDbPath,
      `SELECT description, title FROM tasks WHERE tid = ${tid}`,
    );
    assert.ok(stored);
    assert.equal(stored.description, "");
    assert.ok(stored.title === "" || stored.title.trim().length > 0);
    if (agentType === "claude") await fenceClaudeCompletion(client, tid);
    expectNotCancelled(client, tid, item, cursor);
    await expectConfirmed(client, tid, item);
    expectNoReturn(client, tid, cursor);
    assert.equal(client.tasks.get(tid)!.serverDraft ?? "", "");
  },
);

// Claude reports command completion for an idle blank without an admission.
harnessTest(
  "returns an idle whitespace send to every composer",
  {
    only: ["claude"],
    because: "Checks Claude command completion without admission",
  },
  async ({ client, agentType, backend }) => {
    const tid = await seed(client, agentType);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const cursor = client.frames.length;
      await expectRefused(
        client,
        backend,
        tid,
        client.sendMessage(tid, blank),
        blank,
        cursor,
      );
      await client.waitForTurnIdle(tid);
      const task = client.tasks.get(tid)!;
      assert.equal(task.serverDraft, blank);
      assert.ok(
        !task.messages.some((row) => row.type === "user" && row.pending),
      );
      await peer.waitFor(
        "peer receives the exact returned draft",
        () => peer.tasks.get(tid)?.serverDraft === blank,
      );
      const reloaded = await peer.reloadHistory(tid);
      assert.deepEqual(
        reloaded.messages
          .filter((row) => row.type === "user" && !row.isMeta)
          .map(canonicalUserTextFromDisplayMessage),
        task.messages
          .filter((row) => row.type === "user" && !row.isMeta)
          .map(canonicalUserTextFromDisplayMessage),
      );
      peer.assertHealthy();
    } finally {
      peer.close();
    }
  },
);

// Claude processes deferred commands separately after a gated text-only reply.
harnessTest(
  "returns a deferred whitespace send and delivers the following prompt",
  { only: ["claude"], because: "Uses the gated Claude text-response fixture" },
  async ({ client, agentType, backend }) => {
    const tid = await seed(client, agentType);
    const release = join(backend.wsDir, "send-now-stream.release");
    client.sendMessage(tid, "send-now streaming hold");
    const view = await taskView(client, tid);
    try {
      await expect(
        assistantText(view, "send-now-streaming-prefix"),
      ).toBeVisible();
      const cursor = client.frames.length;
      const normal = 'reply with "after-refused-blank"';
      const refused = client.sendMessage(tid, blank);
      const next = client.sendMessage(tid, normal);
      await client.waitFor("Claude enqueues both sends", () =>
        claudeHasEnqueued(tid, blank, normal),
      );
      writeFileSync(release, "");
      await expectRefused(client, backend, tid, refused, blank, cursor);
      await expect(assistantText(view, "after-refused-blank")).toBeVisible();
      await client.waitForTurnIdle(tid);
      await fenceClaudeCompletion(client, tid);
      expectNotCancelled(client, tid, next, cursor);
      await expectConfirmed(client, tid, next, normal);
      assert.equal(client.tasks.get(tid)!.serverDraft, blank);
    } finally {
      writeFileSync(release, "");
    }
  },
);

// Claude admits browser submissions whose text starts with a slash command.
harnessTest(
  "keeps an admitted Claude slash command out of the composer",
  { only: ["claude"], because: "Checks admission of Claude's /context prompt" },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const cursor = client.frames.length;
    const item = client.sendMessage(tid, "/context");
    await expectSuccessfulTurn(client, tid, cursor);
    await fenceClaudeCompletion(client, tid);
    expectNotCancelled(client, tid, item, cursor);
    await expectConfirmed(client, tid, item);
    expectNoReturn(client, tid, cursor);
  },
);

// Claude admits whitespace attached to a valid image.
harnessTest(
  "keeps whitespace with an admitted Claude image send",
  {
    only: ["claude"],
    because: "Checks Claude command completion after image admission",
  },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const png = Uint8Array.from(
      Buffer.from(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==",
        "base64",
      ),
    );
    const id = crypto.randomUUID();
    await client.uploadDraftImage(tid, id, "photo.png", "image/png", png);
    await client.waitFor("uploaded draft image", () =>
      client.tasks
        .get(tid)
        ?.serverDraftImages.images.some((image) => image.id === id),
    );

    const cursor = client.frames.length;
    const item = client.sendMessage(tid, blank, [{ type: "draft_image", id }]);
    await expect(
      assistantText(
        await taskView(client, tid),
        "image received: image/png 89504e",
      ),
    ).toBeVisible();
    await expectSuccessfulTurn(client, tid, cursor);
    await fenceClaudeCompletion(client, tid);
    expectNotCancelled(client, tid, item, cursor);
    await expectConfirmed(client, tid, item);
    expectNoReturn(client, tid, cursor);
  },
);

// Claude can absorb an otherwise blank submission alongside a Bash tool result.
harnessTest(
  "admits whitespace steering during a held Bash turn",
  { only: ["claude"], because: "Uses Claude's native tool-turn queue" },
  async ({ client, agentType, backend }) => {
    const tid = await seed(client, agentType);
    const release = join(backend.wsDir, "whitespace-steer.release");
    const cursor = client.frames.length;
    client.sendMessage(
      tid,
      `run command while [ ! -f ${release} ]; do sleep 0.1; done; echo whitespace-steer-done`,
    );
    try {
      await client.waitFor(
        "Bash tool starts",
        () => client.toolBlocks(tid, "claude/Bash").length > 0,
      );
      const item = client.sendMessage(tid, blank);
      await client.waitFor("Claude enqueues the steering", () =>
        claudeHasEnqueued(tid, blank),
      );
      writeFileSync(release, "");
      await expectSuccessfulTurn(client, tid, cursor);
      await fenceClaudeCompletion(client, tid);
      expectNotCancelled(client, tid, item, cursor);
      await expectConfirmed(client, tid, item);
      assert.equal(client.tasks.get(tid)!.serverDraft ?? "", "");
      expectNoReturn(client, tid, cursor);
    } finally {
      writeFileSync(release, "");
    }
  },
);

// Claude refuses the submitted blank while the seal leaves a separate draft.
harnessTest(
  "prepends refused whitespace to existing composer text",
  {
    only: ["claude"],
    because: "Uses Claude's whitespace refusal to exercise a nonempty composer",
  },
  async ({ client, agentType, backend }) => {
    const tid = await seed(client, agentType);
    client.saveDraft(tid, "draft");
    await client.waitFor(
      "composer text is saved",
      () => client.tasks.get(tid)?.serverDraft === "draft",
    );
    const cursor = client.frames.length;
    await expectRefused(
      client,
      backend,
      tid,
      client.sendMessage(tid, blank),
      blank + "draft",
      cursor,
    );
    await client.waitForTurnIdle(tid);
    assert.equal(client.tasks.get(tid)?.serverDraft, blank + "draft");
  },
);

// Copilot exposes a user Undo boundary for the verbatim follow-up.
harnessTest(
  "recovers a padded Copilot follow-up exactly once on Undo",
  { only: ["copilot"], because: "Checks Copilot's native Undo boundary" },
  async ({ client, agentType }) => {
    const tid = await seed(client, agentType);
    const cursor = client.frames.length;
    const item = client.sendMessage(tid, padded);
    await expectConfirmed(client, tid, item, padded);
    await expectSuccessfulTurn(client, tid, cursor);
    const anchor = await waitForUserHistoryAnchor(client, tid, padded, {
      canonicalFor: item,
    });
    await confirmConversationUndo(
      client,
      tid,
      await previewUndo(client, tid, anchor),
    );
    await client.waitForHistory();
    assert.deepEqual(
      client.tasks.get(tid)!.recoveredDrafts.map(({ text }) => text),
      [padded],
    );
  },
);
