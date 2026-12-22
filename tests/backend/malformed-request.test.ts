import assert from "node:assert/strict";
import { openNodeWebSocket } from "../../web/src/headless/webSocket";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";

const backendLog = "/tmp/cydo-malformed-request-backend.log";

// The server sends its initial snapshots independently of the request.
const bootstrapTypes = new Set([
  "server_status",
  "catalog_key",
  "workspaces_list",
  "task_types_list",
  "agents_list",
  "tasks_list",
  "notices_list",
  "scan_status",
  "agent_usage",
]);

// Sends one raw frame and checks that the server closes without replying.
async function sendAndAwaitClose(frame: string) {
  const socket = openNodeWebSocket(`ws://127.0.0.1:3940${serverEndpoints.ws}`);
  socket.binaryType = "arraybuffer";
  const frames: string[] = [];
  socket.onmessage = ({ data }: MessageEvent<string | ArrayBuffer>) => {
    frames.push(
      typeof data === "string" ? data : new TextDecoder().decode(data),
    );
  };
  const closed = new Promise<void>((resolve) => {
    socket.onclose = () => resolve();
  });
  await new Promise<void>((resolve, reject) => {
    socket.onopen = () => resolve();
    socket.onerror = () => reject(new Error("WebSocket error before open"));
  });
  socket.onerror = null;
  socket.send(frame);
  await closed;
  const replies = frames.filter(
    (frame) => !bootstrapTypes.has(JSON.parse(frame).type),
  );
  assert.deepEqual(replies, [], `Unexpected reply to ${frame}`);
}

harnessTest(
  "A malformed request closes only its own connection",
  { backendLogPath: backendLog },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType);
    const task = await client.waitFor(`task ${tid}`, () =>
      client.tasks.get(tid),
    );
    for (const frame of [
      // Wrong tid type in an otherwise complete draft write.
      JSON.stringify({
        type: "set_draft",
        tid: "x",
        base_rev: task.draftRev,
        content: "keep editing",
      }),
      // Missing request type.
      JSON.stringify({ tid }),
      // Unknown request type.
      JSON.stringify({ type: "no_such_request", tid }),
      "not json",
    ])
      await sendAndAwaitClose(frame);

    const malformedDraft = JSON.stringify({
      type: "set_draft",
      tid,
      base_rev: task.draftRev,
      content: 42,
      correlation_id: crypto.randomUUID(),
    });
    await sendAndAwaitClose(malformedDraft);
    await client.waitFor(
      "set_draft content decoding error in the backend log",
      () => {
        const lines = readBackendLog(backendLog).split("\n");
        const request = lines.findIndex(
          (line) =>
            line.includes("Invalid WebSocket request from") &&
            line.endsWith(malformedDraft),
        );
        return (
          request >= 0 &&
          lines[request + 1]?.includes("Can't parse string from numeric")
        );
      },
    );

    assert.ok(client.connected, "The other client stays connected");
    const { error } = await client.setTaskTitle(tid, "still served");
    assert.equal(error, undefined);
  },
);
