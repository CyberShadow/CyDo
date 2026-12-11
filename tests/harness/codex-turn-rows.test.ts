import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

const codexV2: Parameters<typeof harnessTest>[1] = {
  only: ["codex"],
  because: "Codex app-server V2 exposes delegated threads and activity items",
  cydoConfig: () => `
log_level: trace
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: gpt-5.6-sol
`,
};

// Codex V2 emits child completion activity on the owner's earlier turn.
harnessTest(
  "Late completion has its own row",
  codexV2,
  async ({ client, backend, agentType }) => {
    const gate = join(backend.wsDir, `codex-row-${randomUUID()}.release`);
    try {
      const owner = await client.createTask(
        agentType,
        `spawn child run held-question gate ${gate}`,
        undefined,
        "blank",
      );
      await client.waitFor("gated child command", () =>
        [...client.tasks.values()].find(
          (task) =>
            task.tid !== null &&
            task.parentTid === owner &&
            task.resourceKind === "codex_thread" &&
            client
              .toolBlocks(task.tid, "codex/commandExecution")
              .some((block) => JSON.stringify(block.input).includes(gate)),
        ),
      );
      await client.waitForTurnIdle(owner, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) =>
            block.type === "text" && block.text.trim() === "spawn child done",
        ),
      );
      writeFileSync(gate, "");
      const view = taskView(client, owner);
      const completion = view.locator(".tool-subtitle", {
        hasText: /^completed \/root\/spike_child$/,
      });
      await client.waitFor(
        "late completion rendered",
        async () => (await completion.count()) === 1,
      );

      const reply = "OWNER_SECOND_REPLY";
      client.sendMessage(owner, `reply with "${reply}"`);
      await client.waitForTurnIdle(owner, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) => block.type === "text" && block.text.trim().includes(reply),
        ),
      );

      const rows = view.locator(".assistant-message");
      const completionRows = rows.filter({ has: completion });
      const replyRows = rows.filter({
        has: view.getByText(reply, { exact: true }),
      });
      await expect(completionRows).toHaveCount(1);
      await expect(replyRows).toHaveCount(1);
      await expect(
        completionRows.filter({ has: view.getByText(reply, { exact: true }) }),
      ).toHaveCount(0);

      const task = client.tasks.get(owner)!;
      const lateRow = task.messages.findIndex(
        (row) =>
          row.type === "assistant" &&
          row.blockIds?.some(
            (id) =>
              (task.blocks.get(id)?.input as { kind?: string } | undefined)
                ?.kind === "completed",
          ),
      );
      const userRow = task.messages.findIndex(
        (row) =>
          row.type === "user" &&
          row.content.some((block) => block.text?.includes(reply)),
      );
      assert(
        lateRow >= 0 && userRow >= 0 && lateRow < userRow,
        `Expected prior-turn activity before the successor prompt (activity row ${lateRow}, user row ${userRow})`,
      );
    } finally {
      rmSync(gate, { force: true });
    }
  },
);

// Codex V2 delegated threads can own a yielded unified exec process.
harnessTest(
  "Late child command stays in its own row",
  codexV2,
  async ({ client, backend, agentType }) => {
    const gate = join(backend.wsDir, `codex-child-row-${randomUUID()}.release`);
    try {
      const owner = await client.createTask(
        agentType,
        `spawn child run background command until test -f '${gate}'; do sleep 0.1; done; printf 'LATE_%s' CHILD_OUTPUT`,
        undefined,
        "blank",
      );
      const child = await client.waitFor(
        "child with yielded command",
        () =>
          [...client.tasks.values()].flatMap((task) =>
            task.tid !== null &&
            task.parentTid === owner &&
            task.resourceKind === "codex_thread" &&
            client
              .toolBlocks(task.tid, "codex/commandExecution")
              .some((block) => JSON.stringify(block.input).includes(gate))
              ? [task.tid]
              : [],
          )[0],
      );
      await client.waitForTurnIdle(child, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) => block.type === "text" && block.text.trim() === "Done.",
        ),
      );
      await client.waitForTurnIdle(owner, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) =>
            block.type === "text" && block.text.trim() === "spawn child done",
        ),
      );
      client.sendMessage(owner, "follow up with child");
      await client.waitForTurnIdle(child, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) =>
            block.type === "text" && block.text.trim() === "Second child reply",
        ),
      );
      writeFileSync(gate, "");
      const view = taskView(client, child);
      const lateOutput = view.getByText("LATE_CHILD_OUTPUT", { exact: true });
      await client.waitFor(
        "late command output",
        async () => (await lateOutput.count()) === 1,
      );
      const rows = view.locator(".assistant-message");
      const commandRow = rows.filter({
        has: view.locator(".tool-name", { hasText: "commandExecution" }),
      });
      const replyRow = rows.filter({
        has: view.getByText("Second child reply", { exact: true }),
      });
      await expect(commandRow).toHaveCount(1);
      await expect(commandRow.filter({ has: lateOutput })).toHaveCount(1);
      await expect(replyRow).toHaveCount(1);
      await expect(replyRow.filter({ has: lateOutput })).toHaveCount(0);
    } finally {
      rmSync(gate, { force: true });
    }
  },
);

// Codex unified exec can finish a yielded root command after another turn.
harnessTest(
  "Late root command completion reaches its row after the next prompt",
  codexV2,
  async ({ client, backend, agentType }) => {
    const gate = join(backend.wsDir, `codex-root-row-${randomUUID()}.release`);
    try {
      const owner = await client.createTask(
        agentType,
        `run background command until test -f '${gate}'; do sleep 0.1; done; printf 'LATE_%s' ROOT_OUTPUT`,
        undefined,
        "blank",
      );
      await client.waitForTurnIdle(owner, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) => block.type === "text" && block.text.trim() === "Done.",
        ),
      );
      const [command] = client.toolBlocks(owner, "codex/commandExecution");
      assert(
        command && !command.result,
        "Expected the gated command to be running",
      );

      const reply = "ROOT_SECOND_REPLY";
      client.sendMessage(owner, `reply with "${reply}"`);
      await client.waitForTurnIdle(owner, undefined, (task) =>
        [...task.blocks.values()].some(
          (block) => block.type === "text" && block.text.trim() === reply,
        ),
      );
      writeFileSync(gate, "");

      const view = taskView(client, owner);
      const lateOutput = view.getByText("LATE_ROOT_OUTPUT", { exact: true });
      await client.waitFor(
        "late root command output",
        async () => (await lateOutput.count()) === 1,
      );
      await client.waitFor(
        "late root command completion and tool result",
        () => {
          const block = client
            .toolBlocks(owner, "codex/commandExecution")
            .find((candidate) => candidate.itemId === command.itemId);
          return block?.completed && block.result;
        },
      );
      const rows = view.locator(".assistant-message");
      const commandRow = rows.filter({
        has: view.locator(".tool-name", { hasText: "commandExecution" }),
      });
      const replyRow = rows.filter({
        has: view.getByText(reply, { exact: true }),
      });
      await expect(commandRow).toHaveCount(1);
      await expect(commandRow.filter({ has: lateOutput })).toHaveCount(1);
      await expect(commandRow.locator(".tool-icon-spinner")).toHaveCount(0);
      await expect(replyRow).toHaveCount(1);
      await expect(replyRow.filter({ has: lateOutput })).toHaveCount(0);
    } finally {
      rmSync(gate, { force: true });
    }
  },
);
