import { readFileSync } from "node:fs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  type Page,
} from "./fixtures";
import { withTestAgentEnvironment } from "../lib/config";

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
    initial_events: 30
`);
  },
});

const markers = Array.from(
  { length: 9 },
  (_, index) => `window-turn-${index + 1}-reply`,
);

async function replyWith(page: Page, marker: string) {
  await sendMessage(page, `Please reply with "${marker}"`);
  await expect(assistantText(page, marker)).toBeVisible();
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
}

async function openWindow(page: Page) {
  await enterSession(page);
  for (const marker of markers) {
    await replyWith(page, marker);
  }
  await page.reload();
  await expect(page.getByTestId("history-load-more")).toBeEnabled();
  await expect(assistantText(page, markers.at(-1)!)).toBeVisible();
  await expect(assistantText(page, markers[0])).toHaveCount(0);
}

async function holdHistoryRequests(page: Page) {
  let holdRequest = false;
  let releaseRequest: (() => void) | undefined;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((frame) => {
        if (
          holdRequest &&
          JSON.parse(frame.toString()).type === "request_history"
        ) {
          holdRequest = false;
          releaseRequest = () => server.send(frame);
        } else {
          server.send(frame);
        }
      });
    },
  );
  return {
    hold() {
      holdRequest = true;
    },
    async release() {
      await expect.poll(() => Boolean(releaseRequest)).toBe(true);
      releaseRequest!();
      releaseRequest = undefined;
    },
  };
}

test("keeps the visible reply stationary while loading earlier history", async ({
  page,
  browserName,
}, testInfo) => {
  expect(browserName).toBe("chromium");
  await page.setViewportSize({ width: 1000, height: 440 });
  const historyRequests = await holdHistoryRequests(page);
  await openWindow(page);

  const list = page.locator(".message-list:visible");
  const row = list.locator(".history-window-row");
  const replies = list
    .getByTestId("assistant-text")
    .filter({ hasText: /window-turn-/ });

  const anchoring = () =>
    list.evaluate((element) => getComputedStyle(element).overflowAnchor);

  const visibleReply = async () => {
    let text: string | null | undefined;
    await expect
      .poll(async () => {
        text = await replies.evaluateAll(
          (elements) =>
            elements.find((element) => {
              const viewport = element
                .closest(".message-list")!
                .getBoundingClientRect();
              const reply = element.getBoundingClientRect();
              return (
                reply.top >= viewport.top && reply.bottom <= viewport.bottom
              );
            })?.textContent,
        );
        return text;
      })
      .toBeTruthy();
    return assistantText(page, text!);
  };

  for (const action of ["more", "all"] as const) {
    const button = row.getByTestId(`history-load-${action}`);
    await expect(button).toBeEnabled();
    await list.evaluate((element) => {
      element.scrollTop = -element.scrollHeight;
    });
    expect(
      await list.evaluate(
        (element) => element.scrollHeight - element.clientHeight,
      ),
    ).toBeGreaterThan(0);
    await expect.poll(anchoring).toBe("auto");
    const anchor = await visibleReply();
    const beforeCount = await replies.count();

    async function sample(stage: string) {
      const measurement = await anchor.evaluate(async (element) => {
        // Wait through a paint so the sample includes native scroll anchoring.
        await new Promise<void>((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
        );
        const list = element.closest(".message-list")!;
        const row = list.querySelector(".history-window-row");
        return {
          y: element.getBoundingClientRect().y,
          scrollTop: list.scrollTop,
          scrollHeight: list.scrollHeight,
          clientHeight: list.clientHeight,
          overflowAnchor: getComputedStyle(list).overflowAnchor,
          rowHeight: row?.getBoundingClientRect().height ?? null,
        };
      });
      const entry = { action, stage, ...measurement };
      await testInfo.attach(`${action}-${stage}`, {
        body: JSON.stringify(entry),
        contentType: "application/json",
      });
      return measurement;
    }

    const before = await sample("before");
    await expect(anchor).toBeInViewport({ ratio: 1 });
    historyRequests.hold();
    await button.click();

    // Give Chromium a paint with the real loading row before forwarding the
    // request, then let the backend stream the earlier history normally.
    await expect(row.locator(".session-loading-progress")).toBeVisible();
    const loading = await sample("loading");
    await historyRequests.release();

    await expect.poll(() => replies.count()).toBeGreaterThan(beforeCount);
    if (action === "more") {
      await expect(button).toBeEnabled();
    } else {
      await expect(row).toHaveCount(0);
    }
    const after = await sample("after");
    expect.soft(loading.overflowAnchor).toBe("none");
    await expect.poll(anchoring).toBe("auto");
    expect.soft(loading.rowHeight).toBe(before.rowHeight);

    expect
      .soft(loading.y - before.y, `${action}: loading moved the reply`)
      .toBe(0);
    expect
      .soft(after.y - before.y, `${action}: prepend moved the reply`)
      .toBe(0);

    if (action === "more") {
      await page.reload();
      await expect(assistantText(page, markers.at(-1)!)).toBeVisible();
      await expect(assistantText(page, markers[0])).toHaveCount(0);
    }
  }
  await page.reload();
  await expect(row.getByTestId("history-load-more")).toBeEnabled();
  const overview = page.getByRole("complementary", {
    name: "Conversation overview",
  });
  await page
    .getByRole("button", { name: "Conversation overview", exact: true })
    .click();
  await expect(overview).toBeVisible();

  const loadMore = row.getByTestId("history-load-more");
  const loadAll = row.getByTestId("history-load-all");
  const beforeMoreCount = await replies.count();
  historyRequests.hold();
  await loadMore.click();
  await expect(row.locator(".session-loading-progress")).toBeVisible();
  await historyRequests.release();
  await expect.poll(() => replies.count()).toBeGreaterThan(beforeMoreCount);
  await expect(loadAll).toBeEnabled();
  await expect(assistantText(page, markers[0])).toHaveCount(0);

  const scrollTop = () => list.evaluate((element) => element.scrollTop);
  await list.evaluate((element) => {
    element.scrollTop = -element.scrollHeight;
  });
  historyRequests.hold();
  await loadAll.click();
  await expect(row.locator(".session-loading-progress")).toBeVisible();

  const beforeWheel = await scrollTop();
  await list.hover({ position: { x: 30, y: 80 } });
  await page.mouse.wheel(0, 60);
  await expect.poll(scrollTop).toBeGreaterThan(beforeWheel);
  const reference = await visibleReply();
  await reference.evaluate((element) => {
    Reflect.set(element, "historyScrollReference", true);
  });
  const measureReference = () =>
    reference.evaluate(async (element) => {
      await new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
      );
      return {
        y: element.getBoundingClientRect().y,
        sameNode: Reflect.get(element, "historyScrollReference") === true,
      };
    });
  await expect(reference).toBeInViewport({ ratio: 1 });
  const held = await measureReference();
  expect(held.sameNode).toBe(true);
  await historyRequests.release();
  await expect(row).toHaveCount(0);
  await expect(assistantText(page, markers[0])).toBeVisible();
  const expanded = await measureReference();
  expect
    .soft(expanded.y - held.y, "Load all moved the reply after wheeling")
    .toBe(0);
  expect(expanded.sameNode, "Load all remounted the reply").toBe(true);

  await list.evaluate((element) => {
    element.scrollTop = 0;
  });
  await expect.poll(anchoring).toBe("none");
  await list.evaluate((element) => {
    element.scrollTop = -element.scrollHeight;
  });
  await expect.poll(anchoring).toBe("auto");
  await replyWith(page, "window-live-reply");
  await expect.poll(anchoring).toBe("auto");
});

test("keeps visible overview entries stationary while loading earlier history", async ({
  page,
}) => {
  await checkOverviewExpansion(page, ["more", "all"]);
});

test("keeps the bottom overview entries stationary when loading all history", async ({
  page,
}) => {
  await checkOverviewExpansion(page, ["all-at-bottom"]);
});

async function checkOverviewExpansion(
  page: Page,
  modes: readonly ("more" | "all" | "all-at-bottom")[],
) {
  await page.setViewportSize({ width: 1000, height: 350 });
  const historyRequests = await holdHistoryRequests(page);
  await openWindow(page);
  const overview = page.getByRole("complementary", {
    name: "Conversation overview",
  });
  await page
    .getByRole("button", { name: "Conversation overview", exact: true })
    .click();
  // Decision 8 keeps the history controls in the transcript.
  const messages = page.locator(".message-list:visible");
  const historyRow = messages.locator(".history-window-row");
  const replies = messages.getByTestId("assistant-text");
  const list = overview.locator("ol");

  for (const mode of modes) {
    const atBottom = mode === "all-at-bottom";
    const action = mode === "more" ? "more" : "all";
    const button = historyRow.getByTestId(`history-load-${action}`);
    await expect(button).toBeEnabled();
    await list.evaluate((element) => {
      element.scrollTop = 30;
    });
    const beforeCount = await replies.count();
    historyRequests.hold();
    await button.click();
    await expect(historyRow.locator(".session-loading-progress")).toBeVisible();
    const anchorText = await list.evaluate((element, atBottom) => {
      element.scrollTop = atBottom
        ? element.scrollHeight
        : element.scrollTop + 24;
      const viewport = element.getBoundingClientRect();
      return [...element.querySelectorAll("li.overview-final")]
        .find((item) => {
          const rect = item.getBoundingClientRect();
          return rect.top >= viewport.top && rect.bottom <= viewport.bottom;
        })
        ?.textContent?.trim();
    }, atBottom);
    expect(anchorText).toBeTruthy();
    const anchor = overview.getByRole("button", {
      name: anchorText!,
      exact: true,
    });
    const sample = () =>
      anchor.evaluate(async (element) => {
        await new Promise<void>((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
        );
        const list = element.closest("ol")!;
        return {
          y: element.getBoundingClientRect().y,
          top: list.getBoundingClientRect().y,
          scrollTop: list.scrollTop,
          height: list.clientHeight,
          scrollHeight: list.scrollHeight,
        };
      });
    const before = await sample();
    await expect(anchor).toBeInViewport({ ratio: 1 });
    expect(before.scrollTop).toBeGreaterThan(0);
    if (atBottom) {
      expect(before.scrollTop).toBe(before.scrollHeight - before.height);
    } else {
      expect(before.scrollTop).toBeLessThan(
        before.scrollHeight - before.height,
      );
    }
    await historyRequests.release();
    await expect.poll(() => replies.count()).toBeGreaterThan(beforeCount);
    if (action === "more") {
      await expect(button).toBeEnabled();
    } else {
      await expect(button).toHaveCount(0);
    }
    const after = await sample();
    expect
      .soft(after.y - before.y, `${mode}: expansion moved the overview entry`)
      .toBe(0);
  }
}
