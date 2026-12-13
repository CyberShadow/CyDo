import assert from "node:assert/strict";
import { harnessTest } from "../lib/harness";

const png = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==",
    "base64",
  ),
);

harnessTest(
  "sealed items return to the composer after a backend restart",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType);
    const draft = await client.waitFor("inert draft task", () =>
      client.tasks.get(tid),
    );
    const { image } = await client.uploadDraftImage(
      tid,
      crypto.randomUUID(),
      "photo.png",
      "image/png",
      png,
    );

    const first = client.seal(tid, draft.draftRev, "a", [image.id]);
    const firstSeal = await client.waitFor("first sealed item", () => {
      const task = client.tasks.get(tid);
      return task?.outbox[0]?.id === first ? task : undefined;
    });
    const second = client.seal(tid, firstSeal.draftRev, "b");
    const queued = await client.waitFor("both sealed items", () => {
      const task = client.tasks.get(tid);
      return task?.outbox[1]?.id === second ? task : undefined;
    });
    assert.deepEqual(
      queued.outbox.map((item) => item.id),
      [first, second],
    );
    assert.deepEqual(queued.outbox[0]!.images, [image]);
    assert.deepEqual(queued.serverDraftImages.images, []);

    client.disconnect();
    await backend.restart();
    await client.reconnect();

    const returned = await client.waitFor("restored composer", () => {
      const task = client.tasks.get(tid);
      return task?.serverDraft === "a\n\nb" ? task : undefined;
    });
    assert.deepEqual(returned.outbox, []);
    assert.deepEqual(returned.serverDraftImages.images, [image]);

    client.subscribeHistory(tid);
    const returnedDiagnostic = (task: typeof returned) =>
      task.messages.filter(
        (message) =>
          message.diagnostic?.subject === "Message returned to the composer",
      );
    await client.waitFor(
      "startup return diagnostic",
      () => returnedDiagnostic(client.tasks.get(tid)!).length === 1,
    );
    const reloaded = await client.reloadHistory(tid);
    const diagnostics = returnedDiagnostic(reloaded);
    assert.equal(diagnostics.length, 1);
    assert.deepEqual(diagnostics[0]!.content, [
      {
        type: "text",
        text: "The server restarted before the message was sent",
      },
    ]);
  },
);
