import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { requestPrompts } from "../lib/outbox-requests";
import { assistantText } from "../lib/rendered-fixtures";

const png = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==",
    "base64",
  ),
);

// The mock emits this image acknowledgment for Claude and Pi.
harnessTest(
  "delivers a referenced draft image and consumes it on acceptance",
  {
    only: ["claude", "pi"],
    because: "Uses the Anthropic mock’s image acknowledgment",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "Reply exactly with Ready");
    const view = messageListView(client, tid);
    await expect(assistantText(view, "Ready")).toBeVisible();
    await client.waitForTurnIdle(tid);

    const id = crypto.randomUUID();
    await client.uploadDraftImage(tid, id, "photo.png", "image/png", png);
    await client.waitFor("uploaded draft image", () =>
      client.tasks
        .get(tid)
        ?.serverDraftImages.images.some((image) => image.id === id),
    );

    client["send"]({
      type: "message",
      tid,
      content: [
        { type: "text", text: "Describe this image" },
        { type: "draft_image", id },
      ],
      correlation_id: crypto.randomUUID(),
    });
    await expect(
      assistantText(view, "image received: image/png 89504e"),
    ).toBeVisible();
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
  },
);

// Both pinned drivers decline image input.
harnessTest(
  "refuses a legacy message with an unsupported image",
  {
    only: ["copilot", "codex"],
    because: "Copilot and Codex both decline image input",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "Reply exactly with Ready");
    await client.waitForTurnIdle(tid);

    const probe = "Reply exactly with Attachment probe";
    client.saveDraft(tid, probe);
    await client.waitFor(
      "saved server draft",
      () => client.tasks.get(tid)?.serverDraft === probe,
    );

    const id = crypto.randomUUID();
    await client.uploadDraftImage(tid, id, "photo.png", "image/png", png);
    await client.waitFor("uploaded draft image", () =>
      client.tasks
        .get(tid)
        ?.serverDraftImages.images.some((image) => image.id === id),
    );

    const images = client.tasks.get(tid)!.serverDraftImages.images.slice();
    const requests = requestPrompts(agentType, probe);
    const cursor = client.frames.length;
    const nonce = crypto.randomUUID();
    client["send"]({
      type: "message",
      tid,
      content: [
        { type: "text", text: probe },
        { type: "draft_image", id },
      ],
      correlation_id: nonce,
    });

    const outcome = await client.waitFor(
      "attachment refusal or agent turn result",
      () =>
        client.frames
          .slice(cursor)
          .find(
            (frame) =>
              ("type" in frame &&
                frame.type === "cydo/submission_rejected" &&
                frame.tid === tid &&
                frame.correlation_id === nonce) ||
              ("event" in frame &&
                frame.tid === tid &&
                frame.event.type === "turn/result"),
          ),
    );
    assert.ok(
      "type" in outcome && outcome.type === "cydo/submission_rejected",
      "Expected an attachment refusal, but the agent returned a turn result",
    );
    assert.equal(outcome.kind, "attachment_rejected");
    assert.equal(
      outcome.reason,
      "This agent does not support image attachments",
    );

    await client.reloadHistory(tid);
    assert.equal(client.tasks.get(tid)?.serverDraft, probe);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, images);
    assert.deepEqual(requests(), []);
    assert.ok(
      !client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "cydo/task_diagnostic" &&
            frame.event.subject === "Failed to submit message",
        ),
      "Attachment refusal must not add a diagnostic to task history",
    );
  },
);
