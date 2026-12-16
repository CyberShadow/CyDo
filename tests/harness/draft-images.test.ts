import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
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

// The mock emits this image acknowledgment for Claude, Pi, and OpenCode.
harnessTest(
  "delivers a referenced draft image and consumes it on acceptance",
  {
    only: ["claude", "pi", "opencode"],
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

// Codex declines image input.
harnessTest(
  "refuses a legacy message with an unsupported image",
  {
    only: ["codex"],
    because: "Codex declines image input",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType);
    await client.waitFor("image refusal on the unstarted Codex task", () => {
      const task = client.tasks.get(tid);
      return (
        task?.inputState === "stopped" &&
        task.imageInputUnavailable ===
          "This agent does not support image attachments"
      );
    });
    client.sendMessage(tid, "Reply exactly with Ready");
    await expect(
      assistantText(messageListView(client, tid), "Ready"),
    ).toBeVisible();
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

const sonnet = "claude-sonnet-4.5";
const haiku = "claude-haiku-4.5";
const opus = "claude-opus-4.6";
const imageReply = "image received: image/png 89504e";
const visionFlag =
  "Copilot image acceptance depends on the catalog's vision flag";

function copilotConfig(model: string, small = model) {
  return `default_agent: copilot
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  copilot:
    driver: copilot
    model_aliases: {large: ${model}, medium: ${model}, small: ${small}}
`;
}

async function startCopilot(client: HarnessClient) {
  const tid = await client.createTask("copilot", "Reply exactly with Ready");
  await expect(
    assistantText(messageListView(client, tid), "Ready"),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
  return tid;
}

async function uploadImage(client: HarnessClient, tid: number) {
  const { image } = await client.uploadDraftImage(
    tid,
    crypto.randomUUID(),
    "photo.png",
    "image/png",
    png,
  );
  await client.waitFor("uploaded draft image", () =>
    client.tasks
      .get(tid)
      ?.serverDraftImages.images.some(({ id }) => id === image.id),
  );
  return image;
}

function sendImage(
  client: HarnessClient,
  tid: number,
  prompt: string,
  id: string,
) {
  const nonce = crypto.randomUUID();
  client.send({
    type: "message",
    tid,
    content: [
      ...(prompt ? [{ type: "text" as const, text: prompt }] : []),
      { type: "draft_image", id },
    ],
    correlation_id: nonce,
  });
  return nonce;
}

async function expectImageRefusal(
  client: HarnessClient,
  tid: number,
  cursor: number,
  nonce: string,
  model: string,
) {
  const outcome = await client.waitFor("Copilot attachment refusal", () =>
    client.frames
      .slice(cursor)
      .find(
        (frame) =>
          "type" in frame &&
          frame.type === "cydo/submission_rejected" &&
          frame.tid === tid &&
          frame.correlation_id === nonce,
      ),
  );
  assert.ok("type" in outcome && outcome.type === "cydo/submission_rejected");
  assert.equal(outcome.kind, "attachment_rejected");
  assert.equal(
    outcome.reason,
    `The current Copilot model (${model}) does not support image input`,
  );
  return outcome.reason;
}

for (const mode of ["legacy", "image-only", "sealed"] as const) {
  const title =
    mode === "image-only"
      ? "Copilot delivers an image-only vision attachment"
      : `Copilot delivers a ${mode} vision attachment`;
  // Copilot image acceptance depends on the catalog's vision flag.
  harnessTest(
    title,
    {
      only: ["copilot"],
      because: visionFlag,
      cydoConfig: copilotConfig(sonnet),
    },
    async ({ client }) => {
      const tid = await startCopilot(client);
      assert.equal(client.tasks.get(tid)!.imageInputUnavailable, undefined);
      const image = await uploadImage(client, tid);
      const prompt = mode === "image-only" ? "" : "Describe this image";
      const logPath = "/tmp/copilot-proxy.log";
      const offset = readFileSync(logPath, "utf8").length;

      const cursor = client.frames.length;
      const nonce =
        mode === "sealed"
          ? client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [
              image.id,
            ])
          : sendImage(client, tid, prompt, image.id);

      const view = messageListView(client, tid);
      const reply = assistantText(view, imageReply);
      await client.waitFor("Copilot acknowledges the image", () => {
        for (const frame of client.frames.slice(cursor)) {
          if (
            "type" in frame &&
            ((frame.type === "cydo/submission_rejected" &&
              frame.correlation_id === nonce) ||
              (frame.type === "draft_updated" && frame.op === "return")) &&
            frame.tid === tid
          )
            assert.fail(frame.reason);
        }
        return reply.isVisible();
      });
      await client.waitForTurnIdle(tid);
      assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
      const dataUrl = `data:image/png;base64,${Buffer.from(png).toString(
        "base64",
      )}`;
      const lastUsers = readFileSync(logPath, "utf8")
        .slice(offset)
        .split("\n")
        .flatMap((line) => {
          const captured = /chat completions requestMessages=(.+)$/.exec(
            line,
          )?.[1];
          if (!captured) return [];
          const messages = JSON.parse(captured) as {
            role: string;
            content: unknown;
          }[];
          return (
            messages
              .filter(({ role, content }) => role === "user" && Array.isArray(content))
              .at(-1)?.content ?? []
          );
        });
      assert.ok(
        lastUsers.some((part) => {
          if (typeof part !== "object" || part === null) return false;
          const imagePart = part as {
            type?: string;
            image_url?: { url?: string };
          };
          return (
            imagePart.type === "image_url" &&
            imagePart.image_url?.url === dataUrl
          );
        }),
        "Copilot provider request must include the uploaded PNG",
      );

      await client.reloadHistory(tid);
      const rows = view.locator(".user-message").filter({
        has: view.locator(`img[src="${dataUrl}"]`),
      });
      await expect(rows).toHaveCount(1);
      if (prompt) await expect(rows).toContainText(prompt);
    },
  );
}

for (const model of [haiku, opus]) {
  // Copilot image acceptance depends on the catalog's vision flag.
  harnessTest(
    `Copilot refuses legacy and sealed images on ${model}`,
    {
      only: ["copilot"],
      because: visionFlag,
      cydoConfig: copilotConfig(model),
    },
    async ({ client }) => {
      const tid = await startCopilot(client);
      assert.equal(
        client.tasks.get(tid)!.imageInputUnavailable,
        `The current Copilot model (${model}) does not support image input`,
      );
      const prompt = "Reply exactly with Attachment probe";
      client.saveDraft(tid, prompt);
      await client.waitFor(
        "saved server draft",
        () => client.tasks.get(tid)?.serverDraft === prompt,
      );
      const image = await uploadImage(client, tid);
      const requests = requestPrompts("copilot", prompt);

      const legacyCursor = client.frames.length;
      const nonce = sendImage(client, tid, prompt, image.id);
      const reason = await expectImageRefusal(
        client,
        tid,
        legacyCursor,
        nonce,
        model,
      );
      const legacy = await client.reloadHistory(tid);
      assert.equal(legacy.serverDraft, prompt);
      assert.deepEqual(legacy.serverDraftImages.images, [image]);
      assert.ok(
        !client.frames
          .slice(legacyCursor)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "cydo/task_diagnostic" &&
              frame.event.subject === "Failed to submit message",
          ),
      );

      const sealCursor = client.frames.length;
      client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [image.id]);
      const returned = await client.waitFor(
        "sealed attachment returned to draft",
        () =>
          client.frames
            .slice(sealCursor)
            .find(
              (frame) =>
                "type" in frame &&
                frame.type === "draft_updated" &&
                frame.tid === tid &&
                frame.op === "return",
            ),
      );
      assert.ok("reason" in returned);
      assert.equal(returned.reason, reason);
      const restored = await client.reloadHistory(tid);
      assert.equal(restored.serverDraft, prompt);
      assert.deepEqual(restored.serverDraftImages.images, [image]);
      assert.deepEqual(restored.outbox, []);
      assert.deepEqual(requests(), []);
    },
  );
}

// Copilot image acceptance depends on the catalog's vision flag.
harnessTest(
  "Copilot rechecks image acceptance after each resume",
  {
    only: ["copilot"],
    because: visionFlag,
    cydoConfig: copilotConfig(sonnet, haiku),
  },
  async ({ client }) => {
    const tid = await startCopilot(client);
    assert.equal(client.tasks.get(tid)!.imageInputUnavailable, undefined);
    const view = messageListView(client, tid);
    const imageReplies = view.locator('[data-testid="assistant-text"]', {
      hasText: imageReply,
    });
    const first = await uploadImage(client, tid);
    sendImage(client, tid, "Describe the first image", first.id);
    await expect(imageReplies).toHaveCount(1);
    await client.waitForTurnIdle(tid);

    async function stopAndSelect(model_class: "small" | "medium") {
      client.closeStdin(tid);
      await client.waitFor("Copilot stopped", () => {
        const task = client.tasks.get(tid);
        return task?.inputState === "stopped" && !task.alive;
      });
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class })).error,
        undefined,
      );
    }

    await stopAndSelect("small");
    const prompt = "Describe the next image";
    client.saveDraft(tid, prompt);
    await client.waitFor(
      "saved server draft",
      () => client.tasks.get(tid)?.serverDraft === prompt,
    );
    const next = await uploadImage(client, tid);
    const cursor = client.frames.length;
    const rejected = sendImage(client, tid, prompt, next.id);
    const reason = await expectImageRefusal(
      client,
      tid,
      cursor,
      rejected,
      haiku,
    );
    await client.waitFor(
      "resumed Haiku advertises the image refusal",
      () => client.tasks.get(tid)?.imageInputUnavailable === reason,
    );
    assert.equal(client.tasks.get(tid)?.serverDraft, prompt);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, [next]);

    await stopAndSelect("medium");
    sendImage(client, tid, prompt, next.id);
    await expect(imageReplies).toHaveCount(2);
    await client.waitForTurnIdle(tid);
    assert.equal(client.tasks.get(tid)!.imageInputUnavailable, undefined);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
  },
);
