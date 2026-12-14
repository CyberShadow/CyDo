import assert from "node:assert/strict";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";

harnessTest(
  "rejects a first submission after its task row is created",
  {},
  async ({ client, agentType, backend }) => {
    const prompts = join(backend.wsDir, ".cydo", "defs", "prompts");
    mkdirSync(prompts, { recursive: true });
    const template = join(prompts, "conversation.md");
    writeFileSync(template, "{{ missing_receipt_fixture_variable }}", {
      flag: "wx",
    });
    try {
      const submission = client.createTask(agentType, "Reply with ready");
      const correlationId = client.sentFrames.at(-1)?.correlation_id;
      assert.equal(typeof correlationId, "string");
      await assert.rejects(submission, /missing_receipt_fixture_variable/);

      await client.waitFor(
        "created task records the preparation failure",
        () => {
          for (const frame of client.frames) {
            if (
              "type" in frame &&
              frame.type === "task_created" &&
              frame.correlation_id === correlationId
            )
              return (
                client.tasks.get(frame.tid)?.status === "pending" &&
                client.tasks.get(frame.tid)?.serverDraft === "Reply with ready"
              );
          }
        },
      );
    } finally {
      rmSync(template);
    }
  },
);
