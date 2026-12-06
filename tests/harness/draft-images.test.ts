import assert from "node:assert/strict";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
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
