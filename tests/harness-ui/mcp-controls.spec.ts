import { copyFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  taskDetailsToggle,
  test,
} from "./fixtures";

// Claude is the first driver to expose live MCP toggle and refresh controls.
test(
  "toggles a Claude MCP server from Task details",
  { tag: "@claude-only" },
  async ({ page }) => {
    const repo = "/tmp/cydo-test-workspace";
    const script = join(repo, "mcp-status-fixture.mjs");
    for (const fixture of [
      "mcp-status-fixture.mjs",
      "third-party-mcp-fixture.mjs",
    ]) {
      copyFileSync(fixture, join(repo, fixture));
    }
    const flag = join(repo, "mcpfixture.flag");
    writeFileSync(flag, "ok");
    writeFileSync(
      join(repo, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          mcpfixture: {
            command: process.execPath,
            args: [script, "stdio", flag, join(repo, "mcpfixture.initialize")],
          },
        },
      }),
    );
    writeFileSync(
      join(repo, ".claude/settings.local.json"),
      JSON.stringify({ enableAllProjectMcpServers: true }),
    );

    const statusRequests: string[] = [];
    const successfulWrites = new Set<string>();
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString()) as Record<string, unknown>;
        if (
          frame.type === "request_mcp_status" &&
          typeof frame.correlation_id === "string"
        )
          statusRequests.push(frame.correlation_id);
      });
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString()) as Record<string, unknown>;
        if (
          frame.type === "task_write_result" &&
          frame.error === undefined &&
          typeof frame.correlation_id === "string"
        )
          successfulWrites.add(frame.correlation_id);
      });
    });

    await enterSession(page);
    await sendMessage(page, 'Please reply with "mcp-controls-ready"');
    await expect(assistantText(page, "mcp-controls-ready")).toBeVisible();
    await taskDetailsToggle(page).click();
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    await panel.getByText("Session", { exact: true }).click();
    // The status snapshot is published before its correlated reply.
    await expect(() => {
      expect(statusRequests.some((id) => successfulWrites.has(id))).toBe(true);
    }).toPass();
    const mcp = panel.locator(".task-panel-row", {
      has: page.getByText("MCP", { exact: true }),
    });
    const fixture = mcp.getByRole("listitem").filter({ hasText: "mcpfixture" });
    await expect(fixture.getByText("Connected", { exact: true })).toBeVisible();
    const cydo = mcp
      .getByRole("listitem")
      .filter({ hasText: "CyDo task tools" });
    await expect(cydo).toBeVisible();
    await expect(cydo.getByRole("button")).toHaveCount(0);

    const disable = fixture.getByRole("button", {
      name: "Disable",
      exact: true,
    });
    // Record the transient DOM state before a fast native acknowledgement can clear it.
    await disable.evaluate((button) => {
      const observer = new MutationObserver(() => {
        if (!(button as HTMLButtonElement).disabled) return;
        button.closest("li")!.dataset.observedPending = "true";
        observer.disconnect();
      });
      observer.observe(button, {
        attributes: true,
        attributeFilter: ["disabled"],
      });
    });
    await disable.click();
    await expect(fixture.getByText("Disabled", { exact: true })).toBeVisible();
    await expect(fixture).toHaveAttribute("data-observed-pending", "true");
    await expect(
      mcp.getByText(/Enable\/Disable is saved in .*\.claude\.json/),
    ).toBeVisible();

    await fixture.getByRole("button", { name: "Enable", exact: true }).click();
    await expect(fixture.getByText("Connected", { exact: true })).toBeVisible();

    const checked = mcp.getByText(/^Live · checked /);
    const previous = await checked.textContent();
    // The label displays time only to the second.
    const displayedSecond = await page.evaluate(() =>
      Math.floor(Date.now() / 1000),
    );
    await page.waitForFunction(
      (second) => Math.floor(Date.now() / 1000) > second,
      displayedSecond,
    );
    const beforeRefresh = statusRequests.length;
    await mcp.getByRole("button", { name: "Refresh", exact: true }).click();
    await expect(() => {
      expect(
        statusRequests
          .slice(beforeRefresh)
          .some((id) => successfulWrites.has(id)),
      ).toBe(true);
    }).toPass();
    await expect(async () => {
      expect(await checked.textContent()).not.toBe(previous);
    }).toPass();
  },
);
