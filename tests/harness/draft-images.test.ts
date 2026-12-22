import { readCopilotProxyLog } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { expectSealedPromptReturn, harnessTest } from "../lib/harness";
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
  "delivers an image sealed from the draft",
  {
    only: ["claude", "pi", "opencode"],
    because: "Uses the Anthropic mock’s image acknowledgment",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "Reply exactly with Ready");
    const view = await messageListView(client, tid);
    await expect(assistantText(view, "Ready")).toBeVisible();
    await client.waitForTurnIdle(tid);

    const id = crypto.randomUUID();
    await client.uploadDraftImage(tid, id, "photo.png", "image/png", png);
    await client.waitFor("uploaded draft image", () =>
      client.tasks
        .get(tid)
        ?.serverDraftImages.images.some((image) => image.id === id),
    );

    client.sendMessage(tid, "Describe this image", [{ type: "draft_image", id }]);
    await expect(
      assistantText(view, "image received: image/png 89504e"),
    ).toBeVisible();
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
  },
);

harnessTest(
  "delivers an image without text",
  {
    only: ["claude", "pi", "opencode"],
    because: "Uses the Anthropic mock’s image acknowledgment",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "Reply exactly with Ready");
    const view = await messageListView(client, tid);
    await expect(assistantText(view, "Ready")).toBeVisible();
    await client.waitForTurnIdle(tid);

    const id = crypto.randomUUID();
    await client.uploadDraftImage(tid, id, "photo.png", "image/png", png);
    await client.waitFor("uploaded draft image", () =>
      client.tasks
        .get(tid)
        ?.serverDraftImages.images.some((image) => image.id === id),
    );

    client.sendMessage(tid, "", [{ type: "draft_image", id }]);
    await expect(
      assistantText(view, "image received: image/png 89504e"),
    ).toBeVisible();
  },
);

// Codex declines image input.
harnessTest(
  "returns a sealed message with an unsupported image",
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
      assistantText(await messageListView(client, tid), "Ready"),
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
    client.seal(tid, client.tasks.get(tid)!.draftRev, probe, [id]);
    await expectImageReturn(
      client,
      tid,
      cursor,
      probe,
      "This agent does not support image attachments",
    );

    await client.reloadHistory(tid);
    assert.equal(client.tasks.get(tid)?.serverDraft, probe);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, images);
    assert.deepEqual(requests(), []);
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
    assistantText(await messageListView(client, tid), "Ready"),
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

async function expectImageReturn(
  client: HarnessClient,
  tid: number,
  cursor: number,
  prompt: string,
  reason: string,
) {
  const returned = await expectSealedPromptReturn(client, tid, cursor, prompt);
  assert.equal(returned.reason, undefined);
  await client.waitFor("attachment return diagnostic", () =>
    client.frames
      .slice(cursor)
      .some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.subject === "Message returned to the composer" &&
          !frame.event.body,
      ),
  );
  await client.waitFor(
    "the composer advertises the attachment refusal",
    () => client.tasks.get(tid)?.imageInputUnavailable === reason,
  );
}

for (const mode of ["image-only", "sealed"] as const) {
  const title =
    mode === "image-only"
      ? "Copilot delivers an image-only vision attachment"
      : "Copilot delivers a sealed vision attachment";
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
      const offset = readCopilotProxyLog().length;

      client.sendMessage(tid, prompt, [{ type: "draft_image", id: image.id }]);
      const view = await messageListView(client, tid);
      await expect(assistantText(view, imageReply)).toBeVisible();
      await client.waitForTurnIdle(tid);
      assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
      const dataUrl = `data:image/png;base64,${Buffer.from(png).toString(
        "base64",
      )}`;
      const lastUsers = readCopilotProxyLog()
        .slice(offset)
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
    `Copilot returns sealed images on ${model}`,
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

      const cursor = client.frames.length;
      client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [image.id]);
      await expectImageReturn(
        client,
        tid,
        cursor,
        prompt,
        `The current Copilot model (${model}) does not support image input`,
      );
      const restored = await client.reloadHistory(tid);
      assert.equal(restored.serverDraft, prompt);
      assert.deepEqual(restored.serverDraftImages.images, [image]);
      assert.deepEqual(restored.outbox, []);
      assert.deepEqual(requests(), []);
    },
  );
}

async function waitForCopilotStopped(client: HarnessClient, tid: number) {
  return client.waitFor("Copilot stopped", () => {
    const task = client.tasks.get(tid);
    return task?.inputState === "stopped" && !task.alive ? task : undefined;
  });
}

// Copilot image acceptance depends on the catalog's vision flag.
harnessTest(
  "Copilot retains a first-send image refusal until the vision model is selected",
  {
    only: ["copilot"],
    because: visionFlag,
    cydoConfig: copilotConfig(sonnet, haiku),
  },
  async ({ client }) => {
    const tid = await client.createTask("copilot");
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "small" })).error,
      undefined,
    );
    const image = await uploadImage(client, tid);
    const prompt = "Describe this image";
    const cursor = client.frames.length;
    const reason = `The current Copilot model (${haiku}) does not support image input`;

    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [image.id]);
    await expectImageReturn(client, tid, cursor, prompt, reason);
    const stopped = await waitForCopilotStopped(client, tid);
    assert.equal(stopped.imageInputUnavailable, reason);
    assert.equal(stopped.serverDraft, prompt);
    assert.deepEqual(stopped.serverDraftImages.images, [image]);

    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "medium" })).error,
      undefined,
    );
    await client.waitFor(
      "image refusal clears for the selected vision model",
      () => client.tasks.get(tid)?.imageInputUnavailable === undefined,
    );
    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [image.id]);
    await expect(
      assistantText(await messageListView(client, tid), imageReply),
    ).toBeVisible();
  },
);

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
    const view = await messageListView(client, tid);
    const imageReplies = view.locator('[data-testid="assistant-text"]', {
      hasText: imageReply,
    });
    const first = await uploadImage(client, tid);
    client.sendMessage(tid, "Describe the first image", [
      { type: "draft_image", id: first.id },
    ]);
    await expect(imageReplies).toHaveCount(1);
    await client.waitForTurnIdle(tid);

    client.closeStdin(tid);
    await waitForCopilotStopped(client, tid);
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "small" })).error,
      undefined,
    );
    const prompt = "Describe the next image";
    client.saveDraft(tid, prompt);
    await client.waitFor(
      "saved server draft",
      () => client.tasks.get(tid)?.serverDraft === prompt,
    );
    const next = await uploadImage(client, tid);
    const cursor = client.frames.length;
    const reason = `The current Copilot model (${haiku}) does not support image input`;
    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [next.id]);
    await expectImageReturn(client, tid, cursor, prompt, reason);
    assert.equal(client.tasks.get(tid)?.serverDraft, prompt);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, [next]);

    client.closeStdin(tid);
    assert.equal(
      (await waitForCopilotStopped(client, tid)).imageInputUnavailable,
      reason,
    );
    client.resumeTask(tid);
    await client.waitFor("same-model Copilot resume", () => {
      const task = client.tasks.get(tid);
      return task?.alive && task.inputState === "ready";
    });
    client.closeStdin(tid);
    const resumedThenStopped = await waitForCopilotStopped(client, tid);
    assert.equal(resumedThenStopped.imageInputUnavailable, reason);
    assert.deepEqual(resumedThenStopped.serverDraftImages.images, [next]);
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "medium" })).error,
      undefined,
    );
    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt, [next.id]);
    await expect(imageReplies).toHaveCount(2);
    await client.waitForTurnIdle(tid);
    assert.equal(client.tasks.get(tid)!.imageInputUnavailable, undefined);
    assert.deepEqual(client.tasks.get(tid)?.serverDraftImages.images, []);
  },
);
