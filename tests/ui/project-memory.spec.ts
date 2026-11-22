import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
} from "./fixtures";
import {
  setupMemory,
  cleanupMemory,
  expectSubtaskResult,
} from "../harness-ui/project-memory-helpers";

test("MEMORY.md absent: framing injected with placeholder body", async ({
  page,
  agentType,
}) => {
  cleanupMemory();

  await enterSession(page);

  // With MEMORY.md absent, CyDo creates the file and injects the framing with
  // the placeholder body "(Memory is currently empty.)".
  const framingMarker = Buffer.from("[CYDO PROJECT MEMORY]").toString("base64");
  await sendMessage(
    page,
    `call task test_memory_check check context contains ${framingMarker}`,
  );
  await expectSubtaskResult(page, "context-check-passed", responseTimeout(agentType));

  const placeholderMarker = Buffer.from("(Memory is currently empty.)").toString("base64");
  await sendMessage(
    page,
    `call task test_memory_check check context contains ${placeholderMarker}`,
  );
  await expect(
    page
      .locator(".tool-result-container .text-content:visible", { hasText: "context-check-passed" })
      .nth(1),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

test("task type with memory: false does not receive memory block", async ({
  page,
  agentType,
}) => {
  setupMemory("- [Test entry](test.md) — MEMORY_OFF_SHOULD_NOT_APPEAR\n");

  try {
    await enterSession(page);

    const framingMarker = Buffer.from("[CYDO PROJECT MEMORY]").toString("base64");
    await sendMessage(
      page,
      `call task test_memory_off check context contains ${framingMarker}`,
    );

    await expectSubtaskResult(page, "context-check-failed", responseTimeout(agentType));
  } finally {
    cleanupMemory();
  }
});

test("memory written by one task is visible to the next task", async ({
  page,
  agentType,
}) => {
  const marker = "CYDO_TEST_PROJECT_MEMORY_CROSSTASK";
  setupMemory(`- [Cross-task test](cross.md) — ${marker}\n`);

  try {
    await enterSession(page);

    // Task 1: confirm memory is present
    const encoded = Buffer.from(marker).toString("base64");
    await sendMessage(
      page,
      `call task test_memory_check check context contains ${encoded}`,
    );
    await expectSubtaskResult(page, "context-check-passed", responseTimeout(agentType));

    // Task 2: a second independent sub-task also sees the same memory
    await sendMessage(
      page,
      `call task test_memory_check check context contains ${encoded}`,
    );
    await expect(
      page
        .locator(".tool-result-container .text-content:visible", { hasText: "context-check-passed" })
        .nth(1),
    ).toBeVisible({ timeout: responseTimeout(agentType) });
  } finally {
    cleanupMemory();
  }
});
