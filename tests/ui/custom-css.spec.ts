import { serverEndpoints } from "../../web/src/serverEndpoints";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  assistantText,
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskPane,
  test,
} from "./fixtures";

test(
  "editing and removing a configured stylesheet updates the open page",
  async ({ page, backend, agentType }) => {
    const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
    const originalConfig = readFileSync(configPath, "utf8");
    const cssPath = join(backend.cwd, "custom.css");
    const property = "--cydo-custom-css-test";
    const writeCss = (value: string) =>
      writeFileSync(cssPath, `:root { ${property}: ${value}; }\n`);
    const computedValue = () =>
      page.locator("html").evaluate(
        (html, name) => getComputedStyle(html).getPropertyValue(name).trim(),
        property,
      );

    try {
      writeCss("first");
      writeFileSync(
        configPath,
        `${originalConfig.trimEnd()}\nui:\n  custom_css: custom.css\n`,
      );
      await enterSession(page);
      await sendMessage(page, 'Please reply with "alpha"');
      const reply = assistantText(page, "alpha");
      await expect(reply).toBeVisible({ timeout: responseTimeout(agentType) });
      await expect.poll(computedValue).toBe("first");

      const document = await page.locator("html").elementHandle();
      writeCss("updated");
      await expect.poll(computedValue).toBe("updated");
      expect(await document.evaluate((html) => html.isConnected)).toBe(true);

      writeFileSync(configPath, originalConfig);
      await expect.poll(computedValue).toBe("");
      expect(await document.evaluate((html) => html.isConnected)).toBe(true);
    } finally {
      writeFileSync(configPath, originalConfig);
      rmSync(cssPath, { force: true });
    }
  },
);

test(
  "reloading rendered task settings evicts an already mounted background pane",
  async ({ page, agentType }) => {
    const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
    const originalConfig = readFileSync(configPath, "utf8");
    let serverUi: unknown;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== serverEndpoints.ws) return;
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "server_status") serverUi = frame.ui;
      });
    });

    try {
      await enterSession(page);
      await sendMessage(page, 'Please reply with "alpha"');
      await expect(assistantText(page, "alpha")).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      const firstPane = taskPane(page, currentTaskTid(page));

      await page.getByRole("link", { name: "New Task", exact: true }).click();
      await sendMessage(page, 'Please reply with "beta"');
      const reply = assistantText(page, "beta");
      await expect(reply).toBeVisible({ timeout: responseTimeout(agentType) });
      await expect(firstPane).toHaveCount(1);

      const document = await page.locator("html").elementHandle();
      writeFileSync(
        configPath,
        `${originalConfig.trimEnd()}
ui:
  performance:
    rendered_tasks:
      target: 1
      unrender_after: {msecs: 125}
      idle_delay: {msecs: 75}
`,
      );
      await expect.poll(() => serverUi, { timeout: 10_000 }).toMatchObject({
        performance: {
          rendered_tasks: {
            target: 1,
            unrender_after_ms: 125,
            idle_delay_ms: 75,
          },
        },
      });
      await expect(firstPane).toHaveCount(0, { timeout: 10_000 });
      await expect(reply).toBeVisible();
      expect(await document.evaluate((html) => html.isConnected)).toBe(true);
    } finally {
      writeFileSync(configPath, originalConfig);
    }
  },
);
