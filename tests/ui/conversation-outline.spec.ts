import { readFileSync } from "node:fs";
import { withTestAgentEnvironment } from "../lib/config";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
  type Locator,
  type Page,
} from "./fixtures";

test.use({
  cydoConfig: async ({}, use) => {
    const original = readFileSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      "utf8",
    );
    const sharedPrefix = withTestAgentEnvironment("").trimEnd() + "\n";
    expect(original.startsWith(sharedPrefix)).toBe(true);
    await use(`${original.slice(sharedPrefix.length).trimEnd()}
ui:
  history:
    initial_events: 8
`);
  },
});

const firstPrompt = 'Please reply with "outline-reply-1"';
const overview = (page: Page) =>
  page.getByRole("complementary", { name: "Conversation overview" });
const toggle = (page: Page) =>
  page.getByRole("button", { name: "Conversation overview", exact: true });
const firstMessage = (page: Page) =>
  page.locator(".message-list .user-message", { hasText: firstPrompt });

async function expectAtBottom(list: Locator) {
  await expect
    .poll(() =>
      list.evaluate((element) => ({
        overflows: element.scrollHeight > element.clientHeight,
        atBottom:
          element.scrollHeight - element.clientHeight - element.scrollTop < 1,
      })),
    )
    .toEqual({ overflows: true, atBottom: true });
}

// The titles of the overview rows inside the bracket's box.
function bracketedRows(list: Locator) {
  return list.evaluate((element) => {
    const bracket = element
      .querySelector(".overview-position")!
      .getBoundingClientRect();
    return Array.from(element.querySelectorAll("li:not(.overview-position)"))
      .map((row) => ({
        title: row.querySelector("button")!.title,
        box: row.getBoundingClientRect(),
      }))
      .filter(({ box }) => box.bottom > bracket.top && box.top < bracket.bottom)
      .map(({ title, box }) =>
        box.top >= bracket.top && box.bottom <= bracket.bottom
          ? title
          : `${title} (partly)`,
      );
  });
}

// Whether the whole bracket is within the list's visible box.
function bracketShown(list: Locator) {
  return list.evaluate((element) => {
    const view = element.getBoundingClientRect();
    const bracket = element
      .querySelector(".overview-position")!
      .getBoundingClientRect();
    return (
      bracket.height > 0 &&
      bracket.top >= view.top &&
      bracket.bottom <= view.bottom
    );
  });
}

// Rows span the list between its gutters; the bracket takes no width from them.
async function expectRowsBetweenGutters(list: Locator, gutter: number) {
  const rows = await list.evaluate((element) => {
    const left = element.getBoundingClientRect().left;
    return Array.from(
      element.querySelectorAll("li:not(.overview-position)"),
      (row) => {
        const box = row.getBoundingClientRect();
        return {
          x: box.left - left,
          widthShortfall: element.clientWidth - box.width,
        };
      },
    );
  });
  expect(rows.length).toBeGreaterThan(0);
  expect(rows).toEqual(
    rows.map(() => ({ x: gutter, widthShortfall: 2 * gutter })),
  );
}

async function openWindow(
  page: Page,
  timeout: number,
  lastReply = "outline-reply-5",
) {
  await enterSession(page);
  for (let turn = 1; turn <= 5; turn++) {
    const reply = turn === 5 ? lastReply : `outline-reply-${turn}`;
    await sendMessage(page, `Please reply with "${reply}"`);
    await expect(assistantText(page, `outline-reply-${turn}`)).toBeVisible({
      timeout,
    });
    await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
      timeout,
    });
  }

  await page.reload();
  await expect(page.getByTestId("history-load-more")).toBeEnabled({ timeout });
  await expect(firstMessage(page)).toHaveCount(0);
}

test("persists the docked overview, jumps to loaded entries and loads earlier history", async ({
  page,
  agentType,
}) => {
  await page.setViewportSize({ width: 1600, height: 1000 });
  const timeout = responseTimeout(agentType);
  await openWindow(
    page,
    timeout,
    "outline-reply-5\n\n" + "Extra paragraph.\n\n".repeat(80) + "End.",
  );
  const pane = overview(page);
  await expect(pane).toHaveCount(0);
  // Short enough for the overview list to overflow.
  await page.setViewportSize({ width: 1600, height: 260 });
  await toggle(page).click();
  await expect(pane).toBeVisible();
  await expectAtBottom(pane.locator("ol"));
  await page.setViewportSize({ width: 1600, height: 1000 });
  const messages = page.locator(".message-list:visible");
  const listBox = (await messages.boundingBox())!;
  const paneBox = (await pane.boundingBox())!;
  expect(listBox.x + listBox.width).toBeLessThanOrEqual(paneBox.x);
  expect(paneBox.y).toBe(listBox.y);

  await page.setViewportSize({ width: 1600, height: 260 });
  await page.reload();
  await expect(toggle(page)).toHaveAttribute("aria-pressed", "true");
  await expect(pane).toBeVisible();
  await expectAtBottom(pane.locator("ol"));
  await page.setViewportSize({ width: 1600, height: 1000 });

  const loaded = assistantText(page, "outline-reply-5");
  await expect(loaded).toBeVisible({ timeout });
  await messages.evaluate((element) => {
    element.scrollTop = element.scrollHeight;
  });
  const relativeTop = async () =>
    (await loaded.boundingBox())!.y - (await messages.boundingBox())!.y;
  await expect.poll(relativeTop).toBeLessThan(0);
  await pane.getByRole("button", { name: /^outline-reply-5/ }).click();
  await expect.poll(relativeTop).toBeGreaterThanOrEqual(-1);
  await expect(loaded).toBeInViewport();

  await expect(firstMessage(page)).toHaveCount(0);
  // Decision 8 keeps the history controls in the transcript.
  await expect(
    pane.getByRole("button", { name: /^Load (more|all)$/ }),
  ).toHaveCount(0);
  const earlierReply = assistantText(page, "outline-reply-4");
  await expect(earlierReply).toHaveCount(0);
  await messages.getByTestId("history-load-more").click();
  await expect(earlierReply).toBeVisible({ timeout });
  await messages.getByTestId("history-load-all").click();
  const firstEntry = pane.locator("button", { hasText: firstPrompt });
  await expect(firstEntry).toBeVisible({ timeout });
  await expect(messages.getByTestId("history-load-more")).toHaveCount(0);
  await firstEntry.click();
  await expect(firstMessage(page)).toBeInViewport({ timeout });
});

test("loads and scrolls to an unloaded overview entry", async ({
  page,
  agentType,
}) => {
  await page.setViewportSize({ width: 1400, height: 720 });
  const timeout = responseTimeout(agentType);
  await openWindow(
    page,
    timeout,
    "outline-reply-5\n\n" + "Extra paragraph.\n\n".repeat(80) + "End.",
  );
  const messages = page.locator(".message-list:visible");
  const target = messages
    .getByTestId("assistant-text")
    .filter({ hasText: "outline-reply-2" });
  await expect(target).toHaveCount(0);
  await toggle(page).click();
  const entry = overview(page).getByRole("button", {
    name: "outline-reply-2",
    exact: true,
  });
  // Leave the transcript at the latest reply, below the jump target.
  await messages.evaluate((element) => {
    element.scrollTop = 0;
  });
  await expect(entry).toBeEnabled();
  await entry.click();
  await expect(target).toBeInViewport({ ratio: 1, timeout });
  await expect(entry).toBeEnabled({ timeout });
});

test("jumps to assistant replies in block and row source modes", async ({
  page,
  agentType,
}) => {
  const timeout = responseTimeout(agentType);
  await page.setViewportSize({ width: 1400, height: 720 });
  await enterSession(page);
  await sendMessage(page, firstPrompt);
  const reply = assistantText(page, "outline-reply-1");
  await expect(reply).toBeVisible({ timeout });
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
    timeout,
  });
  const rowId = await reply.evaluate(
    (element) => element.closest(".message-wrapper")!.id,
  );
  const row = page.locator(`[id="${rowId}"]`);

  await sendMessage(
    page,
    'Please reply with "long-tail\n\n' +
      "Extra paragraph.\n\n".repeat(90) +
      'End."',
  );
  await expect(assistantText(page, "long-tail")).toBeVisible({ timeout });
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
    timeout,
  });

  await toggle(page).click();
  const entry = overview(page).getByRole("button", {
    name: "outline-reply-1",
    exact: true,
  });
  const transcript = page.locator(".message-list:visible");
  const scrollToBottom = () =>
    transcript.evaluate((element) => {
      element.scrollTop = 0;
    });

  await entry.click();
  await expect(reply).toBeInViewport();
  await row.getByTitle("Show source", { exact: true }).press("Enter");
  const blockSource = row.locator(".markdown-source");
  await expect(blockSource).toBeVisible();
  await scrollToBottom();
  await expect(blockSource).not.toBeInViewport();
  await entry.click();
  await expect(blockSource).toBeInViewport();

  await row.locator(".view-source-btn").press("Enter");
  await expect(row).toHaveClass(/show-source/);
  await scrollToBottom();
  await expect(row).not.toBeInViewport();
  await entry.click();
  await expect(row).toBeInViewport();
});

test("opens the overview at the transcript's position", async ({
  page,
  agentType,
}) => {
  const timeout = responseTimeout(agentType);
  await page.setViewportSize({ width: 1400, height: 720 });
  await enterSession(page);
  const idle = () =>
    expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
      timeout,
    });
  const toolPrompt = "run command seq 300";
  await sendMessage(page, toolPrompt);
  const transcript = page.locator(".message-list:visible");
  const toolCall = transcript.locator(".tool-call");
  await expect(toolCall).toContainText("300", { timeout });
  await idle();
  for (let turn = 1; turn <= 6; turn++) {
    await sendMessage(page, `Please reply with "outline-reply-${turn}"`);
    await expect(assistantText(page, `outline-reply-${turn}`)).toBeVisible({
      timeout,
    });
    await idle();
  }

  const middle = assistantText(page, "outline-reply-1");
  for (const width of [1400, 390]) {
    // Short enough for the overview list to overflow.
    await page.setViewportSize({ width, height: 260 });
    const pane =
      width > 768
        ? overview(page)
        : page.getByRole("dialog", { name: "Conversation overview" });
    const close = async () => {
      if (width > 768) await toggle(page).click();
      else
        await pane
          .getByRole("button", { name: "Close conversation overview" })
          .click();
      await expect(pane).toHaveCount(0);
    };

    // At the viewport's bottom edge, this is the last visible entry.
    await middle.evaluate((element) => {
      element.scrollIntoView({ block: "end" });
    });
    await expect(middle).toBeInViewport();
    const position = () => transcript.evaluate((element) => element.scrollTop);
    const before = await position();
    await toggle(page).click();
    await expect(middle).toBeInViewport();
    await expect(
      pane.getByRole("button", { name: "outline-reply-1", exact: true }),
    ).toBeInViewport();
    const list = pane.locator("ol");
    await expect
      .poll(() => bracketedRows(list))
      .toEqual([
        "Done.",
        'Please reply with "outline-reply-1"',
        "outline-reply-1",
      ]);
    await expectRowsBetweenGutters(list, width > 768 ? 6 : 4);
    // The docked pane narrows the transcript; the mobile dialog covers it.
    if (width <= 768) expect(await position()).toBe(before);
    await close();
    if (width <= 768) expect(await position()).toBe(before);

    // Inside the tool call, no message with an overview entry is visible.
    await toolCall.evaluate((element) => {
      element.scrollIntoView({ block: "center" });
    });
    const promptMessage = transcript.locator(".user-message", {
      hasText: toolPrompt,
    });
    await expect(promptMessage).not.toBeInViewport();
    await toggle(page).click();
    await expect(toolCall).toBeInViewport();
    await expect(promptMessage).not.toBeInViewport();
    await expect(
      pane.locator("button", { hasText: toolPrompt }),
    ).toBeInViewport();
    await expect
      .poll(() => bracketedRows(pane.locator("ol")))
      .toEqual([`Session start: agentic: ${toolPrompt}`]);
    await close();
  }
});

test("follows the transcript with the bracket", async ({ page, agentType }) => {
  const timeout = responseTimeout(agentType);
  await page.setViewportSize({ width: 1400, height: 720 });
  await enterSession(page);
  const send = async (reply: string) => {
    await sendMessage(page, `Please reply with "${reply}"`);
    await expect(assistantText(page, reply)).toBeVisible({ timeout });
    await expect(page.locator(".banner-processing:visible")).toHaveCount(0, {
      timeout,
    });
  };
  const replies = Array.from(
    { length: 8 },
    (_, turn) => `outline-reply-${turn + 1}`,
  );
  for (const reply of replies) await send(reply);

  // Short enough for the overview list to overflow.
  await page.setViewportSize({ width: 1400, height: 260 });
  await toggle(page).click();
  const list = overview(page).locator("ol");
  await expectAtBottom(list);
  const listTop = () => list.evaluate((element) => element.scrollTop);
  const showInTranscript = (reply: string) =>
    assistantText(page, reply).evaluate((element) => {
      element.scrollIntoView({ block: "end" });
    });
  const bracket = async () => ({
    rows: await bracketedRows(list),
    shown: await bracketShown(list),
  });
  const expectBracketOn = (reply: string, shown: boolean) =>
    expect
      .poll(bracket)
      .toEqual({ rows: expect.arrayContaining([reply]), shown });

  for (const reply of [...replies].reverse()) {
    await showInTranscript(reply);
    await expectBracketOn(reply, true);
  }

  // The list stays still under the pointer.
  await list.hover();
  const hovered = await listTop();
  await showInTranscript("outline-reply-8");
  await expectBracketOn("outline-reply-8", false);
  expect(await listTop()).toBe(hovered);

  // Follow again, then move the list away by hand.
  await page.mouse.move(0, 0);
  await showInTranscript("outline-reply-7");
  await expectBracketOn("outline-reply-7", true);
  // The transcript's very end, where new output comes into view.
  await page.locator(".message-list:visible").evaluate((element) => {
    element.scrollTop = 0;
  });
  await expectBracketOn("outline-reply-8", true);
  await list.hover();
  await list.evaluate(
    (element) =>
      new Promise((resolve) => {
        element.addEventListener("scroll", resolve, { once: true });
        element.scrollTop = 0;
      }),
  );
  await page.mouse.move(0, 0);

  // New output leaves it there.
  await send("outline-reply-9");
  await expectBracketOn("outline-reply-9", false);
  expect(await listTop()).toBe(0);

  // Scrolling the transcript to other entries resumes following.
  await showInTranscript("outline-reply-6");
  await expectBracketOn("outline-reply-6", true);
});

test("covers the mobile viewport and closes on selection", async ({
  page,
  agentType,
}) => {
  const viewport = { width: 390, height: 844 };
  const timeout = responseTimeout(agentType);
  await openWindow(
    page,
    timeout,
    "outline-reply-5\n\n" + "Extra paragraph.\n\n".repeat(80) + "End.",
  );
  await page.getByTestId("history-load-more").click();
  const target = assistantText(page, "outline-reply-4");
  await expect(target).toBeVisible({ timeout });
  await page.setViewportSize(viewport);
  const pane = page.getByRole("dialog", { name: "Conversation overview" });
  const close = pane.getByRole("button", {
    name: "Close conversation overview",
  });
  const toggleSidebar = page.locator(".hamburger-btn:visible");
  const taskSettings = page.locator(".task-bar-panel-toggle:visible");
  await toggle(page).click();
  await expect(pane).toBeVisible();
  expect(await pane.boundingBox()).toEqual({ x: 0, y: 0, ...viewport });

  await pane.getByRole("button").last().focus();
  await page.keyboard.press("Tab");
  await expect(close).toBeFocused();
  expect(
    await close.evaluate((element) => {
      const style = getComputedStyle(element);
      return {
        width: style.outlineWidth,
        style: style.outlineStyle,
        radius: style.borderRadius,
      };
    }),
  ).toEqual({ width: "1px", style: "solid", radius: "0px" });
  expect(
    await pane.evaluate(
      (element) => getComputedStyle(element, "::backdrop").backgroundColor,
    ),
  ).toBe("rgba(0, 0, 0, 0)");
  await page.keyboard.press("Shift+Tab");
  await expect(pane.getByRole("button").last()).toBeFocused();
  await close.click();

  await toggleSidebar.click();
  await expect(page.locator(".sidebar-backdrop")).toBeVisible();
  await page.keyboard.press("Control+Shift+L");
  await close.click();
  await expect(pane).toHaveCount(0);
  await page
    .locator(".sidebar-backdrop")
    .click({ position: { x: 380, y: 400 } });

  await taskSettings.click();
  await expect(taskSettings).toHaveAttribute("aria-expanded", "true");
  await page.keyboard.press("Control+Shift+L");
  await pane.getByRole("heading", { name: "Conversation overview" }).click();
  await expect(taskSettings).toHaveAttribute("aria-expanded", "true");
  await page.keyboard.press("Escape");
  await expect(pane).toHaveCount(0);
  await expect(taskSettings).toHaveAttribute("aria-expanded", "true");
  await taskSettings.click();
  await expect(taskSettings).toHaveAttribute("aria-expanded", "false");

  await page.locator(".message-list:visible").evaluate((element) => {
    element.scrollTop = 0;
  });
  await expect(target).not.toBeInViewport();

  // Short enough for the overview list to overflow.
  await page.setViewportSize({ width: viewport.width, height: 260 });
  await toggle(page).click();
  await expectAtBottom(pane.locator("ol"));
  // Crossing the breakpoint while open replaces the list element.
  await page.setViewportSize({ width: 1400, height: 260 });
  await expectAtBottom(overview(page).locator("ol"));
  await overview(page)
    .locator("ol")
    .evaluate((element) => {
      element.scrollTop = 0;
    });
  await page.setViewportSize({ width: viewport.width, height: 260 });
  await expectAtBottom(pane.locator("ol"));
  await pane
    .getByRole("button", { name: "outline-reply-4", exact: true })
    .click();
  await expect(pane).toHaveCount(0);
  await expect(target).toBeInViewport({ timeout });
});

test("shows loading instead of entries during replacement replay", async ({
  page,
  agentType,
}) => {
  let hold = false;
  let release: (() => void) | undefined;
  let heldEnd = false;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (client) => {
      const server = client.connectToServer();
      const held: Parameters<typeof client.send>[0][] = [];
      server.onMessage((data) => {
        if (
          hold &&
          (held.length ||
            JSON.parse(data.toString()).type === "task_history_end")
        ) {
          held.push(data);
          heldEnd = true;
        } else client.send(data);
      });
      release = () => {
        hold = false;
        for (const data of held.splice(0)) client.send(data);
      };
    },
  );

  await openWindow(page, responseTimeout(agentType));
  // Short enough for the overview list to overflow.
  await page.setViewportSize({ width: 1280, height: 260 });
  await toggle(page).click();
  await expect
    .poll(() => page.evaluate(() => localStorage.getItem("outlineOpen")))
    .toBe("true");
  hold = true;
  try {
    await page.reload();
    await expect.poll(() => heldEnd).toBe(true);
    const pane = overview(page);
    await expect(pane.getByRole("status")).toHaveText("Loading conversation…");
    await expect(pane.locator("ol button")).toHaveCount(0);
  } finally {
    release!();
  }
  await expect(
    overview(page).getByRole("button", { name: /^outline-reply-5/ }),
  ).toBeVisible();
  await expectAtBottom(overview(page).locator("ol"));
});
