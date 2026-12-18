import assert from "node:assert/strict";
import { appendFileSync, copyFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";

// These drivers expose the structured results from a local stdio MCP server.
harnessTest(
  "third-party structured MCP result retains its server identity",
  {
    only: ["claude", "codex", "copilot"],
    because:
      "Checks the structured result paths of the Claude, Codex, and Copilot MCP drivers",
  },
  async ({ client, agentType }) => {
    const repo = "/tmp/cydo-test-workspace";
    const script = join(repo, "third-party-mcp-fixture.mjs");
    copyFileSync("third-party-mcp-fixture.mjs", script);
    const command = process.execPath;
    const args = [script];
    switch (agentType) {
      case "claude":
        writeFileSync(
          join(repo, ".mcp.json"),
          JSON.stringify({
            mcpServers: { mcpfixture: { command, args } },
          }),
        );
        writeFileSync(
          join(repo, ".claude/settings.local.json"),
          JSON.stringify({
            enableAllProjectMcpServers: true,
          }),
        );
        break;
      case "codex":
        appendFileSync(
          join(process.env.CODEX_HOME!, "config.toml"),
          [
            "",
            "[mcp_servers.mcpfixture]",
            `command = ${JSON.stringify(command)}`,
            `args = ${JSON.stringify(args)}`,
            "",
          ].join("\n"),
        );
        break;
      case "copilot":
        writeFileSync(
          join(process.env.COPILOT_HOME!, "mcp-config.json"),
          JSON.stringify({
            mcpServers: {
              mcpfixture: { type: "local", command, args, tools: ["*"] },
            },
          }),
        );
        break;
    }
    const tool =
      agentType === "copilot"
        ? "mcpfixture-structured_note"
        : "mcp__mcpfixture__structured_note";
    const tid = await client.createTask(
      agentType,
      `call permissiontool ${tool} {}`,
      "blank",
    );
    await client.waitForTurnIdle(tid, (state) =>
      [...state.blocks.values()].some(
        (block) =>
          block.name === "structured_note" && block.result !== undefined,
      ),
    );
    const task = client.tasks.get(tid)!;
    const block = [...task.blocks.values()].find(
      (item) => item.name === "structured_note",
    );
    assert.ok(block);
    assert.equal(block.toolServer, "mcpfixture");
    assert.equal(block.result?.isError ?? false, false);
    assert.match(JSON.stringify(block.result?.content), /MCP fixture output/);
    const payload = block.result?.toolResult;
    const structured =
      agentType === "claude"
        ? (payload as { structuredContent: unknown }).structuredContent
        : payload;
    assert.deepEqual(structured, { note: "MCP fixture output", count: 1 });
    const row = (await taskView(client, tid)).locator(".tool-call", {
      hasText: "structured_note",
    });
    await expect(row.locator(".tool-result-header")).toBeVisible();
    await expect(row.locator(".tool-result-container")).toHaveText(
      JSON.stringify({ note: "MCP fixture output", count: 1 }),
    );
  },
);
