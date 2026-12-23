import assert from "node:assert/strict";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import {
  assertWake,
  hasAgentReply,
  waitForSleep,
  waitPrompt,
  waitUntilOptions,
} from "../lib/wait-until";

harnessTest(
  "A task sleeps until another task has ended",
  waitUntilOptions,
  async ({ client, agentType }) => {
    const target = await client.createTask(agentType, 'reply with "b-ready"');
    await client.waitFor("target replies", () =>
      hasAgentReply(client, target, "b-ready"),
    );
    await client.waitForTurnIdle(target);

    const waiter = await client.createTask(
      agentType,
      waitPrompt(`cydo wait-task ${target}`, 3_600, true),
    );
    await waitForSleep(client, waiter);
    await endTask(client, target);

    await assertWake(
      client,
      waiter,
      "The condition you were waiting for is met: Test marker is ready",
    );
    assert.match(
      client
        .systemMessages(waiter, "Wait ended")[0]!
        .content.flatMap((block) => (block.type === "text" ? [block.text] : []))
        .join(""),
      /Last check \(exit 0\):\s+```\s*completed/,
    );
  },
);
