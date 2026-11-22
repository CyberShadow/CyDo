import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

// Default-agent coverage in the legacy master matrix.
test(
  "editing and removing a configured stylesheet updates the open page",
  { tag: "@claude-only" },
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
