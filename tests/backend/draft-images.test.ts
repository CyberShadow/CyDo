import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";

const png = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==",
    "base64",
  ),
);
const first = {
  id: "f17eb328-a82e-4e47-95a0-e74daae77ef0",
  name: "First photo #1.png",
  media_type: "image/png",
};
const second = {
  id: "23189bde-bc44-4358-93a7-6edc691cf680",
  name: "Second photo.png",
  media_type: "image/png",
};

async function createPendingTask(client: HarnessClient, agentName: string) {
  const correlationId = crypto.randomUUID();
  client["send"]({
    type: "create_task",
    workspace: "local",
    project_path: "/tmp/cydo-test-workspace",
    entry_point: "agentic",
    agent_name: agentName,
    content: [],
    correlation_id: correlationId,
  });
  const tid = await client.waitFor("pending draft task", () => {
    for (const frame of client.frames) {
      if (
        "type" in frame &&
        frame.type === "task_created" &&
        frame.correlation_id === correlationId
      ) {
        return frame.tid;
      }
    }
    return undefined;
  });
  assert.equal(client.tasks.get(tid)?.status, "pending");
  return tid;
}

function upload(client: HarnessClient, tid: number, image: typeof first) {
  return client.uploadDraftImage(
    tid,
    image.id,
    image.name,
    image.media_type,
    png,
  );
}

function getImage(tid: number, id: string) {
  const url = new URL("/_/api/draft-image", "http://127.0.0.1:3940");
  url.search = new URLSearchParams({ tid: String(tid), id }).toString();
  return fetch(url);
}

async function expectImages(
  client: HarnessClient,
  tid: number,
  expected: (typeof first)[],
) {
  const list = await client.waitFor(
    `task ${tid} draft image count reaches ${expected.length}`,
    () => {
      const current = client.tasks.get(tid)?.serverDraftImages;
      return current?.images.length === expected.length ? current : undefined;
    },
  );
  assert.deepEqual(list.images, expected);
  return list;
}

harnessTest(
  "syncs uploaded draft images in order and includes them after reconnect",
  {},
  async ({ client, agentType }) => {
    const tid = await createPendingTask(client, agentType);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await expectImages(peer, tid, []);

      const firstUpload = await upload(client, tid, first);
      assert.deepEqual(firstUpload.image, first);
      assert.equal(
        (await expectImages(peer, tid, [first])).seq,
        firstUpload.seq,
      );
      const secondUpload = await upload(client, tid, second);
      assert.deepEqual(secondUpload.image, second);
      assert.ok(secondUpload.seq > firstUpload.seq);
      assert.equal(
        (await expectImages(peer, tid, [first, second])).seq,
        secondUpload.seq,
      );

      client.disconnect();
      await client.reconnect();
      const reconnected = await expectImages(client, tid, [first, second]);
      assert.ok(reconnected.seq >= secondUpload.seq);

      const response = await getImage(tid, first.id);
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("content-type"), first.media_type);
      assert.deepEqual(new Uint8Array(await response.arrayBuffer()), png);
    } finally {
      peer.close();
    }
  },
);

harnessTest(
  "removes a draft image from both clients",
  {},
  async ({ client, agentType }) => {
    const tid = await createPendingTask(client, agentType);
    await upload(client, tid, first);
    await upload(client, tid, second);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      const before = await expectImages(client, tid, [first, second]);
      await expectImages(peer, tid, [first, second]);

      client.removeDraftImages(tid, [first.id, second.id]);
      assert.equal((await expectImages(client, tid, [])).seq, before.seq);
      assert.equal((await expectImages(peer, tid, [])).seq, before.seq);
    } finally {
      peer.close();
    }
  },
);

harnessTest(
  "returns 404 for an image after its pending draft task is deleted",
  {},
  async ({ client, agentType }) => {
    const tid = await createPendingTask(client, agentType);
    await upload(client, tid, first);
    const before = await getImage(tid, first.id);
    assert.equal(before.status, 200);
    await before.arrayBuffer();

    client["send"]({ type: "delete_task", tid });
    await client.waitFor(
      "pending draft task deletion",
      () => !client.tasks.has(tid),
    );
    const after = await getImage(tid, first.id);
    assert.equal(after.status, 404);
    await after.arrayBuffer();
  },
);
