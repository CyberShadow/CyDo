import assert from "node:assert/strict";
import { rmSync, writeFileSync } from "node:fs";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

const workspace = "/tmp/cydo-test-workspace";
const launcher = `${workspace}/outbox-restart-agent`;
const hold = `${launcher}.hold`;

const png = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==",
    "base64",
  ),
);

harnessTest(
  "sealed items return to the composer after a backend restart",
  {
    cydoConfig(agentType) {
      const executable =
        process.env[`CYDO_${agentType.toUpperCase()}_BIN`] ?? agentType;
      writeFileSync(
        launcher,
        `#!/bin/sh
until [ ! -f "${hold}" ]; do sleep 0.05; done
exec '${executable.replaceAll("'", "'\\''")}' "$@"
`,
        { mode: 0o755 },
      );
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
    },
  },
  async ({ client, agentType, backend }) => {
    writeFileSync(hold, "");
    try {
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
      await backend.crash();
      rmSync(hold);
      await backend.start();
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
      assert.equal(diagnostics[0]!.diagnostic?.severity, "warning");
      assert.deepEqual(diagnostics[0]!.content, [
        {
          type: "text",
          text: "The server restarted before the message was sent",
        },
      ]);

      // Text only: not every agent accepts the image attachment.
      client.seal(tid, reloaded.draftRev, "a\n\nb");
      await client.waitForTurnIdle(tid, (task) =>
        task.messages.some((message) => message.type === "assistant"),
      );
      const beforeEnd = client.frames.length;
      await endTask(client, tid);
      await client.waitFor("history invalidated by the exit", () =>
        client.frames
          .slice(beforeEnd)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_reload" &&
              frame.tid === tid,
          ),
      );
      const ended = await client.reloadHistory(tid);
      assert.ok(
        ended.messages.some(
          (message) =>
            message.type === "user" &&
            canonicalUserTextFromDisplayMessage(message).includes("a\n\nb"),
        ),
      );
      assert.ok(ended.messages.some((message) => message.type === "assistant"));
      assert.equal(returnedDiagnostic(ended).length, 0);
    } finally {
      rmSync(hold, { force: true });
    }
  },
);
