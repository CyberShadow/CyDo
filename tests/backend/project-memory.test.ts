import { expect, rescope } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { sendFromComposer } from "../lib/session-lifecycle";
import { harnessTest } from "../lib/harness";
import {
  setupMemory,
  cleanupMemory,
  expectSubtaskResult,
} from "../lib/project-memory";

harnessTest(
  "MEMORY.md absent: framing injected with placeholder body",
  {},
  async ({ client, agentType }) => {
    cleanupMemory();

    // With MEMORY.md absent, CyDo creates the file and injects the framing with
    // the placeholder body "(Memory is currently empty.)".
    const framingMarker = Buffer.from("[CYDO PROJECT MEMORY]").toString(
      "base64",
    );
    const tid = await client.createTask(
      agentType,
      `call task test_memory_check check context contains ${framingMarker}`,
    );
    await expectSubtaskResult(client, agentType, tid, "context-check-passed");
    // The subtask result anchors the parent's turn.
    await client.waitForTurnIdle(tid);

    const placeholderMarker = Buffer.from(
      "(Memory is currently empty.)",
    ).toString("base64");
    await sendFromComposer(
      client,
      tid,
      `call task test_memory_check check context contains ${placeholderMarker}`,
    );
    // rescope: V1 master project-memory.spec.ts:103
    await expect(
      rescope(
        (await taskView(client, tid))
          .activePane.locator(".tool-result-container .text-content:visible", {
            hasText: "context-check-passed",
          })
          .nth(1),
        "memory-placeholder",
      ),
    ).toBeVisible();
  },
);

harnessTest(
  "task type with memory: false does not receive memory block",
  {},
  async ({ client, agentType }) => {
    setupMemory("- [Test entry](test.md) — MEMORY_OFF_SHOULD_NOT_APPEAR\n");

    try {
      const framingMarker = Buffer.from("[CYDO PROJECT MEMORY]").toString(
        "base64",
      );
      const tid = await client.createTask(
        agentType,
        `call task test_memory_off check context contains ${framingMarker}`,
      );

      await expectSubtaskResult(client, agentType, tid, "context-check-failed");
    } finally {
      cleanupMemory();
    }
  },
);

harnessTest(
  "memory written by one task is visible to the next task",
  {},
  async ({ client, agentType }) => {
    const marker = "CYDO_TEST_PROJECT_MEMORY_CROSSTASK";
    setupMemory(`- [Cross-task test](cross.md) — ${marker}\n`);

    try {
      // Task 1: confirm memory is present
      const encoded = Buffer.from(marker).toString("base64");
      const tid = await client.createTask(
        agentType,
        `call task test_memory_check check context contains ${encoded}`,
      );
      await expectSubtaskResult(client, agentType, tid, "context-check-passed");
      // The subtask result anchors the parent's turn.
      await client.waitForTurnIdle(tid);

      // Task 2: a second independent sub-task also sees the same memory
      await sendFromComposer(
        client,
        tid,
        `call task test_memory_check check context contains ${encoded}`,
      );
      // rescope: V1 master project-memory.spec.ts:208
      await expect(
        rescope(
          (await taskView(client, tid))
            .activePane.locator(
              ".tool-result-container .text-content:visible",
              { hasText: "context-check-passed" },
            )
            .nth(1),
          "memory-next-task",
        ),
      ).toBeVisible();
    } finally {
      cleanupMemory();
    }
  },
);
