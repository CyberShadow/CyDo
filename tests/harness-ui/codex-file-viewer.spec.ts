import {
  test,
  expect,
  enterSession,
  sendMessage,
  endSession,
  responseTimeout,
} from "./fixtures";

/**
 * Test the full-content chain: create (full_content) + update (patch_text)
 * produces a resolved edit chain. The cumulative view should show the net
 * change from the original empty file to the final content.
 */
// Codex only: drives Codex fileChange and apply_patch previews through live
// and replayed events (ef922516).
test("cumulative diff shows net change after codex create and update", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  const timeout = responseTimeout(agentType);

  // Create the file first (full_content mode — gives base content).
  await sendMessage(page, "codex filechange create fixture");
  await expect(
    page.locator('[data-testid="assistant-text"]', { hasText: "Done." }).last(),
  ).toBeVisible({ timeout });

  // Update the file (patch_text mode — chains off the create's contentAfter).
  await sendMessage(page, "codex filechange update fixture");
  await expect(
    page.locator('[data-testid="assistant-text"]', { hasText: "Done." }),
  ).toHaveCount(2, { timeout });

  // End the session and reload to read the saved Codex history.
  await endSession(page);
  await page.reload();

  // Open file viewer from the last file change (the update).
  // Wait for both create and update tool calls to load before clicking,
  // to avoid clicking the create (first) tool call due to a timing race.
  const tools = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: /fileChange/i }) });
  await expect(tools).toHaveCount(2, { timeout });
  await tools.last().locator(".tool-view-file").dispatchEvent("click");

  await expect(page.locator(".file-viewer")).toBeVisible();

  const contentViewer = page.locator(".file-viewer .content-viewer");

  // Switch to cumulative view.
  await contentViewer.getByRole("button", { name: "Cumulative" }).click();

  // The cumulative diff shows the net change: empty → final content.
  await expect(contentViewer.locator(".diff-view")).toContainText(
    "hello from update fixture",
  );
});

// Checks streaming Markdown from Codex’s native fileChange item.
test("live codex fileChange markdown add renders inline preview and rendered viewer tab", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "codex markdown add fixture");
  await expect(
    page.locator('[data-testid="assistant-text"]', { hasText: "Done." }).last(),
  ).toBeVisible({ timeout });

  const tool = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: /fileChange/i }) })
    .last();
  await expect(tool).toBeVisible({ timeout });
  await expect(tool.locator(".write-content-markdown")).toContainText(
    "Inline Preview",
  );

  await tool.locator(".tool-view-file").dispatchEvent("click");
  await expect(page.locator(".file-viewer")).toBeVisible();

  const contentViewer = page.locator(".file-viewer .content-viewer");
  const tabs = contentViewer.locator(".content-viewer-tabs");
  const rendered = tabs.getByRole("button", { name: "Rendered", exact: true });
  const live = tabs.getByRole("button", { name: "Live", exact: true });
  const body = contentViewer.locator(".content-viewer-body");
  await expect(rendered).toHaveClass(/\bactive\b/);
  await expect(body).toContainText("Inline Preview");
  await expect(tabs.getByRole("button")).toHaveText([
    "Source",
    "Diff",
    "Cumulative",
    "Rendered",
    "Live",
  ]);
  await page.evaluate(() => document.fonts.ready.then(() => undefined));

  for (const width of [665, 769, 821]) {
    await test.step(`File viewer tabs at ${width} × 844`, async () => {
      await page.setViewportSize({ width, height: 844 });

      const clippedTabs = await tabs.evaluate((strip) => {
        const bounds = strip.getBoundingClientRect();
        return Array.from(strip.querySelectorAll("button"))
          .filter((button) => {
            const rect = button.getBoundingClientRect();
            return (
              rect.left < bounds.left ||
              rect.right > bounds.right ||
              rect.top < bounds.top ||
              rect.bottom > bounds.bottom
            );
          })
          .map((button) => button.textContent?.trim());
      });
      expect(clippedTabs, "Tabs outside the viewer tab strip").toEqual([]);

      await live.click();
      await expect(live).toHaveClass(/\bactive\b/);
      await rendered.click();
      await expect(rendered).toHaveClass(/\bactive\b/);
      await expect(body).toContainText("Inline Preview");
    });
  }
});

// Codex only: the native fileChange card nests the diff-source toggle around the rendered-file toggle.
test(
  "copy and source controls sit side by side on a nested Markdown opening fence",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    await enterSession(page);
    const timeout = responseTimeout(agentType);

    await sendMessage(page, "codex markdown fence add fixture");
    await expect(
      page
        .locator('[data-testid="assistant-text"]', { hasText: "Done." })
        .last(),
    ).toBeVisible({ timeout });

    const tool = page
      .locator(".tool-call")
      .filter({ has: page.locator(".tool-name", { hasText: /fileChange/i }) })
      .last();
    const outer = tool.locator(".markdown-diff-wrap").first();
    const inner = outer.locator(".markdown-diff-wrap");
    const outerToggle = outer.locator(":scope > .markdown-toggle-btn");
    const innerToggle = inner.locator(":scope > .markdown-toggle-btn");
    const copy = inner.locator(
      ":scope > .markdown > .code-pre-wrap:first-child > .btn-copy",
    );

    await expect(outerToggle).toHaveAttribute("title", "Show source");
    await expect(innerToggle).toHaveAttribute("title", "Show source");
    await inner.hover();
    await expect(copy).toBeVisible();
    const copyBox = (await copy.boundingBox())!;
    const innerBox = (await innerToggle.boundingBox())!;
    const outerBox = (await outerToggle.boundingBox())!;
    // Still exercise pointer actionability when the layout assertions fail.
    expect
      .soft(copyBox.y, "Copy is level with the inner toggle")
      .toBe(innerBox.y);
    expect
      .soft(copyBox.x + copyBox.width, "Copy leaves a one-pixel gap")
      .toBe(innerBox.x - 1);
    expect
      .soft(
        innerBox.x + innerBox.width,
        "Inner toggle is left of the outer toggle",
      )
      .toBeLessThanOrEqual(outerBox.x);

    await innerToggle.click({ timeout: 5000 });
    await expect(innerToggle).toHaveAttribute("title", "Show rendered");
    await innerToggle.click();
    await expect(innerToggle).toHaveAttribute("title", "Show source");

    await page
      .context()
      .grantPermissions(["clipboard-read", "clipboard-write"], {
        origin: "http://localhost:3940",
      });
    await page.bringToFront();
    const probe = await page.evaluate(async () => {
      await navigator.clipboard.writeText("__cydo_clipboard_probe__");
      return navigator.clipboard.readText();
    });
    expect(probe).toBe("__cydo_clipboard_probe__");

    await copy.click();
    await expect
      .poll(() => page.evaluate(() => navigator.clipboard.readText()))
      .toBe(
        "echo 'This opening fence contains a long line that extends across the nested Markdown preview and past the corner controls.'\n",
      );
  },
);
