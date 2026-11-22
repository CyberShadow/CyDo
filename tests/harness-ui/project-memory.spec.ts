import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
} from "./fixtures";
import { existsSync, rmSync } from "fs";
import {
  MEMORY_DIR,
  setupMemory,
  cleanupMemory,
  expectSubtaskResult,
} from "./project-memory-helpers";

test("project memory is injected into first user message", async ({
  page,
  agentType,
}) => {
  const marker = "CYDO_TEST_PROJECT_MEMORY_MARKER_INJECT";
  setupMemory(`- [Test entry](test.md) — ${marker}\n`);

  try {
    await enterSession(page);

    const encoded = Buffer.from(marker).toString("base64");
    await sendMessage(
      page,
      `call task test_memory_check check context contains ${encoded}`,
    );

    await expectSubtaskResult(page, "context-check-passed", responseTimeout(agentType));
  } finally {
    cleanupMemory();
  }
});

// Copilot excluded: the Copilot mock lacked check_user_text, the oracle
// used here (cf79f027).
test("project memory marker appears in user message text (not only system prompt)", { tag: "@no-copilot" }, async ({
  page,
  agentType,
}) => {

  const marker = "CYDO_TEST_PROJECT_MEMORY_IN_USER_TEXT";
  setupMemory(`- [User text test](user_text.md) — ${marker}\n`);

  try {
    await enterSession(page);

    // check user text contains confirms the marker is in the user message body
    // specifically, not just somewhere in the API request (e.g. system field).
    const encoded = Buffer.from(marker).toString("base64");
    await sendMessage(
      page,
      `call task test_memory_check check user text contains ${encoded}`,
    );

    await expectSubtaskResult(page, "context-check-passed", responseTimeout(agentType));
  } finally {
    cleanupMemory();
  }
});

test("read-only task can write to memory carve-out", async ({
  page,
  agentType,
}) => {
  const markerFile = `${MEMORY_DIR}/test_rw_carveout.md`;
  setupMemory("- [Test](test.md)\n");
  if (existsSync(markerFile)) rmSync(markerFile);

  try {
    await enterSession(page);

    // The sub-task is read_only: true, so writes to the project tree are
    // blocked — but the always_rw carve-out must allow writes to the memory dir.
    await sendMessage(
      page,
      `call task test_memory_check_ro run command touch ${markerFile}`,
    );

    await expectSubtaskResult(page, "Done.", responseTimeout(agentType));
    expect(existsSync(markerFile)).toBe(true);
  } finally {
    if (existsSync(markerFile)) rmSync(markerFile);
    cleanupMemory();
  }
});

test("worktree-bound task writes via absolute path land in canonical store", async ({
  page,
  agentType,
}) => {
  const markerFile = `${MEMORY_DIR}/test_wt_write.md`;
  setupMemory("- [Test](test.md)\n");
  if (existsSync(markerFile)) rmSync(markerFile);

  try {
    await enterSession(page);

    // The worktree task has its main project dir downgraded to ro; only the
    // worktree itself is rw.  The always_rw carve-out must let the absolute
    // path to the canonical memory dir through.
    await sendMessage(
      page,
      `call task test_memory_write_wt run command touch ${markerFile}`,
    );

    await expectSubtaskResult(page, "Done.", responseTimeout(agentType));
    // File must exist in the canonical store, not just in a now-destroyed worktree.
    expect(existsSync(markerFile)).toBe(true);
  } finally {
    if (existsSync(markerFile)) rmSync(markerFile);
    cleanupMemory();
  }
});
