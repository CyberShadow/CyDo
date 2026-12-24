import assert from "node:assert/strict";
import { existsSync, rmSync } from "node:fs";
import { harnessTest } from "../lib/harness";
import {
  MEMORY_DIR,
  setupMemory,
  cleanupMemory,
  expectSubtaskResult,
} from "../lib/project-memory";

harnessTest(
  "project memory is injected into first user message",
  {},
  async ({ client, agentType }) => {
    const marker = "CYDO_TEST_PROJECT_MEMORY_MARKER_INJECT";
    setupMemory(`- [Test entry](test.md) — ${marker}\n`);

    try {
      const encoded = Buffer.from(marker).toString("base64");
      const tid = await client.createTask(
        agentType,
        `call task test_memory_check check context contains ${encoded}`,
      );

      await expectSubtaskResult(client, agentType, tid, "context-check-passed");
    } finally {
      cleanupMemory();
    }
  },
);

// Copilot excluded: the Copilot mock lacked check_user_text, the oracle
// used here (cf79f027).
harnessTest(
  "project memory marker appears in user message text (not only system prompt)",
  {
    except: ["copilot"],
    because: "The Copilot mock lacks the check_user_text oracle",
  },
  async ({ client, agentType }) => {
    const marker = "CYDO_TEST_PROJECT_MEMORY_IN_USER_TEXT";
    setupMemory(`- [User text test](user_text.md) — ${marker}\n`);

    try {
      // check user text contains confirms the marker is in the user message body
      // specifically, not just somewhere in the API request (e.g. system field).
      const encoded = Buffer.from(marker).toString("base64");
      const tid = await client.createTask(
        agentType,
        `call task test_memory_check check user text contains ${encoded}`,
      );

      await expectSubtaskResult(client, agentType, tid, "context-check-passed");
    } finally {
      cleanupMemory();
    }
  },
);

harnessTest(
  "read-only task can write to memory carve-out",
  {},
  async ({ client, agentType }) => {
    const markerFile = `${MEMORY_DIR}/test_rw_carveout.md`;
    setupMemory("- [Test](test.md)\n");
    if (existsSync(markerFile)) rmSync(markerFile);

    try {
      // The sub-task is read_only: true, so writes to the project tree are
      // blocked — but the always_rw carve-out must allow writes to the memory dir.
      const tid = await client.createTask(
        agentType,
        `call task test_memory_check_ro run command touch ${markerFile}`,
      );

      await expectSubtaskResult(client, agentType, tid, "Done.");
      assert.ok(existsSync(markerFile));
    } finally {
      if (existsSync(markerFile)) rmSync(markerFile);
      cleanupMemory();
    }
  },
);

harnessTest(
  "worktree-bound task writes via absolute path land in canonical store",
  {},
  async ({ client, agentType }) => {
    const markerFile = `${MEMORY_DIR}/test_wt_write.md`;
    setupMemory("- [Test](test.md)\n");
    if (existsSync(markerFile)) rmSync(markerFile);

    try {
      // The worktree task has its main project dir downgraded to ro; only the
      // worktree itself is rw.  The always_rw carve-out must let the absolute
      // path to the canonical memory dir through.
      const tid = await client.createTask(
        agentType,
        `call task test_memory_write_wt run command touch ${markerFile}`,
      );

      await expectSubtaskResult(client, agentType, tid, "Done.");
      // File must exist in the canonical store, not just in a now-destroyed worktree.
      assert.ok(existsSync(markerFile));
    } finally {
      if (existsSync(markerFile)) rmSync(markerFile);
      cleanupMemory();
    }
  },
);
