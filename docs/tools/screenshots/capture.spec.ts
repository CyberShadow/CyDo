import { expect, test, type BrowserContext, type Page } from '@playwright/test';

const OUTPUT_DIR = process.env.SCREENSHOT_OUTPUT || '/tmp/screenshots';

async function capture(page: Page, name: string) {
  // Let the browser deliver resize observations for the rendered content.
  await page.evaluate(() => new Promise<void>((resolve) => {
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()));
  }));
  expect(await page.locator('.toast-item-error').count(), 'error toasts').toBe(0);
  await page.screenshot({ path: `${OUTPUT_DIR}/${name}.png` });
}

let cookies: Awaited<ReturnType<BrowserContext['cookies']>>;

test.beforeAll(async ({ browser, baseURL }) => {
  const context = await browser.newContext({ baseURL });
  try {
    const page = await context.newPage();
    await page.goto('/_/auth/login');
    await page.getByLabel('Password').fill('screenshot');
    await page.getByRole('button', { name: 'Log in' }).click();
    await page.waitForURL('/');
    cookies = await context.cookies();
  } finally {
    await context.close();
  }
});

for (const theme of ['dark', 'light'] as const) {
  test.describe(`${theme} theme`, () => {
    test.beforeEach(async ({ page, context }) => {
      await context.addCookies(cookies);
      await page.addInitScript((t) => {
        localStorage.setItem('theme', t);
      }, theme);
    });

    test('main-page', async ({ page }) => {
      await page.goto('/');
      // Wait for welcome page with project list
      await page.locator('.welcome-page-header .logo-banner').waitFor({ state: 'visible', timeout: 30_000 });
      await capture(page, `main-page-${theme}`);
    });

    test('new-task', async ({ page }) => {
      await page.goto('/open-source/cydo');
      await page.locator('.task-type-picker').waitFor({ state: 'visible', timeout: 30_000 });
      await expect(page.locator('.task-bar-loading')).toHaveCount(0);
      await expect(page.locator('.sidebar-subtasks-summary').first()).toBeVisible();
      await expect(page.locator('.sidebar-loading-item')).toHaveCount(0);
      await expect(page.getByRole('combobox')).toHaveValue('claude');
      await capture(page, `new-task-${theme}`);
    });

    test('conversation', async ({ page }) => {
      // Navigate to the cydo project in the open-source workspace
      await page.goto('/open-source/cydo');

      // Wait for the child-less conversation task to appear (alive after resume)
      await page.locator('.sidebar-item[data-tid="9060"]')
        .waitFor({ state: 'visible', timeout: 60_000 });

      // Wait for the alive status icon
      await page.locator('.sidebar-item[data-tid="9060"] .task-type-icon.alive')
        .waitFor({ state: 'visible', timeout: 30_000 });

      // Click on the task to view conversation
      await page.locator('.sidebar-item[data-tid="9060"]').click();

      // Wait for conversation messages to load
      await page.locator('.message.assistant-message').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      // Wait for inline suggestion chips in assistant prose
      const chip = page.locator('.assistant-message .suggestion-chip')
        .getByText('review the updated plan');
      await chip.waitFor({ state: 'visible', timeout: 60_000 });
      await chip.scrollIntoViewIfNeeded();

      await capture(page, `conversation-${theme}`);
    });

    test('file-viewer', async ({ page }) => {
      // Navigate to the ae project in the open-source workspace
      await page.goto('/open-source/ae');

      // Wait for task 1039 to appear in the sidebar (alive after resume)
      await page.locator('.sidebar-item[data-tid="1039"]')
        .waitFor({ state: 'visible', timeout: 60_000 });
      await page.locator('.sidebar-item[data-tid="1039"] .task-type-icon.alive')
        .waitFor({ state: 'visible', timeout: 30_000 });
      await page.locator('.sidebar-item[data-tid="1039"]').click();

      // Wait for messages to load
      await page.locator('.message.assistant-message').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      await page.getByRole('button', { name: /^Files \d+$/ }).click();
      const viewer = page.locator('.file-viewer');
      await expect(viewer).toBeVisible();
      const zlib = viewer.locator('.file-tree-item[title$="utils/zlib.d"]');
      await zlib.click();
      await expect(zlib).toHaveClass(/\bselected\b/);
      await viewer.getByRole('button', { name: 'Diff', exact: true }).click();
      const addedLine = viewer.locator('.diff-added .diff-code:not(.syntax-code)')
        .filter({ hasText: 'The quick brown fox jumps over the lazy dog' }).first();
      await expect(addedLine).toBeInViewport();
      await expect(page.getByText(/^The Python websockets library API changed/)).toBeInViewport();

      await capture(page, `file-viewer-${theme}`);
    });

    test('search', async ({ page }) => {
      // Navigate to conversation view first for a richer background
      await page.goto('/open-source/cydo');

      // Wait for task 9060 to appear and click it
      await page.locator('.sidebar-item[data-tid="9060"]')
        .waitFor({ state: 'visible', timeout: 60_000 });
      await page.locator('.sidebar-item[data-tid="9060"]').click();
      await page.locator('.message.assistant-message').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      // Open search popup
      await page.keyboard.press('Control+k');
      await page.locator('.search-popup').waitFor({ state: 'visible', timeout: 5_000 });
      await page.getByRole('checkbox', { name: /Include sub-tasks/ }).check();

      // Type a query that matches tasks across workspaces
      await page.locator('.search-input').fill('implement');

      // The top-level-only query has fewer results than the visible list.
      await expect(page.locator('.search-result-item').nth(9)).toBeInViewport();

      await capture(page, `search-${theme}`);
    });

    test('tool-calls', async ({ page }) => {
      // Navigate to the cydo project and open the implement task with tool calls
      await page.goto('/open-source/cydo');

      await page.locator('.sidebar-item[data-tid="1658"]').click();
      // Wait for the implement task (tid 1700) in the selected parent's expanded tree
      await page.locator('.sidebar-item[data-tid="1700"]')
        .waitFor({ state: 'visible', timeout: 60_000 });
      await page.locator('.sidebar-item[data-tid="1700"]').click();

      // Wait for tool call elements to render (Edit, Bash, etc.)
      await page.locator('.tool-call:visible').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      // Scroll down to show a mix of tool calls (edits and bash commands)
      const toolCalls = page.locator('.tool-call:visible');
      const count = await toolCalls.count();
      if (count > 4) {
        // Scroll to show tool calls in the middle of the session
        await toolCalls.nth(Math.min(4, count - 1)).scrollIntoViewIfNeeded();
        await page.waitForTimeout(300);
      }

      await capture(page, `tool-calls-${theme}`);
    });

    // ── Mobile screenshots (portrait) ────────────────────────────────

    test('mobile-main-page', async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });
      await page.goto('/');
      await page.locator('.welcome-page-header .logo-banner').waitFor({ state: 'visible', timeout: 30_000 });
      await capture(page, `mobile-main-page-${theme}`);
    });

    test('mobile-new-task', async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });
      await page.goto('/open-source/cydo');
      await page.locator('.task-type-picker').waitFor({ state: 'visible', timeout: 30_000 });
      await expect(page.locator('.task-bar-loading')).toHaveCount(0);
      await expect(page.getByRole('combobox')).toHaveValue('claude');
      await capture(page, `mobile-new-task-${theme}`);
    });

    test('mobile-file-viewer', async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });

      // Navigate to the ae project — same task as desktop file-viewer
      await page.goto('/open-source/ae');

      // On mobile, sidebar is hidden. Open it via hamburger, select task, it auto-closes.
      await page.locator('.hamburger-btn').first()
        .waitFor({ state: 'visible', timeout: 30_000 });
      await page.locator('.hamburger-btn').first().click();
      await page.locator('.sidebar').waitFor({ state: 'visible', timeout: 5_000 });

      await page.locator('.sidebar-item[data-tid="1039"]')
        .waitFor({ state: 'visible', timeout: 60_000 });
      await page.locator('.sidebar-item[data-tid="1039"]').click();

      // Sidebar auto-closes on task select; wait for conversation messages
      await page.locator('.message.assistant-message').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      await capture(page, `mobile-conversation-${theme}`);
    });

    test('mobile-sidebar', async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });

      // Navigate to the cydo project — same task as desktop conversation
      await page.goto('/open-source/cydo');

      // Open sidebar, select task (auto-closes), then reopen sidebar for screenshot
      await page.locator('.hamburger-btn').first()
        .waitFor({ state: 'visible', timeout: 30_000 });
      await page.locator('.hamburger-btn').first().click();
      await page.locator('.sidebar').waitFor({ state: 'visible', timeout: 5_000 });

      await page.locator('.sidebar-item[data-tid="9060"]')
        .waitFor({ state: 'visible', timeout: 60_000 });
      await page.locator('.sidebar-item[data-tid="9060"]').click();

      // Wait for messages to load in background
      await page.locator('.message.assistant-message').first()
        .waitFor({ state: 'visible', timeout: 30_000 });

      // Reopen sidebar for the screenshot
      await page.locator('.task-bar:visible .hamburger-btn')
        .waitFor({ state: 'visible', timeout: 5_000 });
      await page.locator('.task-bar:visible .hamburger-btn').click();
      await page.locator('.sidebar').waitFor({ state: 'visible', timeout: 5_000 });

      await capture(page, `mobile-sidebar-${theme}`);
    });
  });
}
