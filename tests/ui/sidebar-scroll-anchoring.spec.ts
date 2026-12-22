import {
  assistantText,
  currentTaskTid,
  enterSession,
  expect,
  killSession,
  sendMessage,
  test,
  type Page,
} from "./fixtures";
import type { Locator } from "@playwright/test";

const sidebarRow = (page: Page, tid: number) =>
  page.locator(`.sidebar-list > .sidebar-item[data-tid="${tid}"]`);

const rowTop = (row: Locator) =>
  row.evaluate(
    (element) =>
      element.getBoundingClientRect().top -
      element.parentElement!.getBoundingClientRect().top,
  );

async function positionRow(row: Locator, top: number) {
  const offset = await rowTop(row);
  await row.evaluate(async (element, delta) => {
    element.parentElement!.scrollTop += delta;
    await new Promise<void>((resolve) =>
      requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
    );
  }, offset - top);
  expect(Math.abs((await rowTop(row)) - top)).toBeLessThanOrEqual(1);
}

async function expectRowTop(row: Locator, top: number) {
  expect(Math.abs((await rowTop(row)) - top)).toBeLessThanOrEqual(1);
}

test("oldest-first sidebar anchors task updates and reveals selections", async ({
  page,
  agentType,
}) => {
  const peer = await page.context().newPage();
  const tids: number[] = [];
  for (let index = 0; index < 9; index++) {
    await enterSession(peer);
    const title = `sidebar scroll row ${index}`;
    await sendMessage(peer, `Please reply with "${title}"`);
    await expect(assistantText(peer, title)).toBeVisible();
    tids.push(currentTaskTid(peer));
    if (index === 0 || index === 2 || index === 8) {
      await killSession(peer, agentType);
      await peer.getByRole("button", { name: "Archive", exact: true }).click();
      await expect(
        peer.getByRole("button", { name: "Unarchive", exact: true }),
      ).toBeVisible();
    }
  }

  // Keep the archive group present across restores. Only one row should enter
  // or leave the active list.
  const target = sidebarRow(page, tids[1]!);
  const older = sidebarRow(page, tids[2]!);
  const selected = sidebarRow(page, tids[4]!);
  const witness = sidebarRow(page, tids[6]!);
  const changing = sidebarRow(page, tids[8]!);
  const archive = peer.getByRole("button", { name: "Archive", exact: true });
  const restore = peer.getByRole("button", { name: "Unarchive", exact: true });
  await page.bringToFront();
  await page.goto(`/task/${tids[4]}`);
  await page.addStyleTag({ content: ".sidebar-list { max-height: 93px; }" });
  await expect(selected).toHaveClass(/\bactive\b/);
  await expect(changing).toHaveCount(0);
  // The load can be warm, from the peer's cache, and list the focused task
  // early: wait for the other rows before positioning any.
  await expect(witness).toHaveCount(1);
  await expect(page.locator(".sidebar-loading-item")).toHaveCount(0);

  await test.step("anchor newer task updates with the selection visible or scrolled away", async () => {
    for (const row of [selected, witness]) {
      await positionRow(row, 31);
      if (row === selected)
        await expect(selected).toBeInViewport({ ratio: 0.95 });
      else await expect(selected).not.toBeInViewport();

      await restore.click();
      await expect(changing).toHaveCount(1);
      await expect(changing).not.toBeInViewport();
      await expectRowTop(row, 31);
      await archive.click();
      await expect(changing).toHaveCount(0);
      await expectRowTop(row, 31);
    }
  });

  await test.step("keep the row and scroll offset fixed across older task updates", async () => {
    await peer.goto(`/task/${tids[2]}`);
    const scrollTop = () =>
      page.locator(".sidebar-list").evaluate((list) => list.scrollTop);
    for (const row of [selected, witness]) {
      await positionRow(row, 31);
      await expect(row).toBeInViewport({ ratio: 0.95 });
      if (row === witness) await expect(selected).not.toBeInViewport();
      const before = await scrollTop();

      await restore.click();
      await expect(older).toHaveCount(1);
      await expect(older).not.toBeInViewport();
      expect(await rowTop(older)).toBeLessThan(0);
      await expectRowTop(row, 31);
      expect(await scrollTop()).toBe(before);

      await archive.click();
      await expect(older).toHaveCount(0);
      await expectRowTop(row, 31);
      expect(await scrollTop()).toBe(before);
    }
    await peer.goto(`/task/${tids[8]}`);
  });

  await test.step("reveal a distant manual selection during insertion", async () => {
    await positionRow(selected, 31);
    await expect(target).not.toBeInViewport();
    await page.keyboard.press("Control+k");
    await page.locator(".search-input").fill("sidebar scroll row 1");
    const result = page.locator(".search-result-item").filter({
      has: page.getByText("sidebar scroll row 1", { exact: true }),
    });
    await result.evaluate(
      (element, { restored, incoming }) => {
        const list = document.querySelector(".sidebar-list")!;
        const incomingRow = list.querySelector(`[data-tid="${incoming}"]`)!;
        const observer = new MutationObserver(() => {
          const inserted =
            list.querySelector(`[data-tid="${restored}"]`) !== null;
          const activated = incomingRow.classList.contains("active");
          if (!inserted && !activated) return;
          observer.disconnect();
          list.setAttribute("data-same-commit", String(inserted && activated));
        });
        observer.observe(list, { childList: true });
        observer.observe(incomingRow, { attributeFilter: ["class"] });
        const parse = JSON.parse;
        JSON.parse = (...args: Parameters<typeof JSON.parse>) => {
          const frame = parse(...args);
          if (
            (frame?.type === "task_updated" || frame?.type === "task_catalog_updated") &&
            frame.task.tid === restored &&
            !frame.task.archived
          ) {
            JSON.parse = parse;
            const task = Object.getOwnPropertyDescriptor(frame, "task")!;
            // The control handler first reads task inside the batch flush.
            Object.defineProperty(frame, "task", {
              get() {
                Object.defineProperty(frame, "task", task);
                (element as HTMLElement).click();
                return task.value;
              },
            });
          }
          return frame;
        };
      },
      { restored: tids[8], incoming: tids[1] },
    );
    await restore.click();
    await expect(changing).toHaveCount(1);
    await expect(target).toHaveClass(/\bactive\b/);
    await expect(page.locator(".sidebar-list")).toHaveAttribute(
      "data-same-commit",
      "true",
    );
    await expectRowTop(target, 0);
  });

  await test.step("a focus hint reveals only from a visible selection", async () => {
    await selected.evaluate((element: HTMLElement) => element.click());
    await positionRow(selected, 31);
    await expect(target).not.toBeInViewport();
    await sendMessage(page, `call ask ${tids[1]} sidebar visible question`);
    await expect(target).toHaveClass(/\bactive\b/);
    await expectRowTop(target, 0);

    const other = sidebarRow(page, tids[3]!);
    await other.evaluate((element: HTMLElement) => element.click());
    await expect(other).toHaveClass(/\bactive\b/);
    // The selection touches the top edge with no overlap.
    await positionRow(other, -(await other.evaluate((el) => el.offsetHeight)));
    await expect(other).not.toBeInViewport();
    await expect(target).not.toBeInViewport();
    const before = await rowTop(witness);
    await sendMessage(page, `call ask ${tids[1]} sidebar offscreen question`);
    await expect(target).toHaveClass(/\bactive\b/);
    await expect(target).not.toBeInViewport();
    await expectRowTop(witness, before);
  });
});
