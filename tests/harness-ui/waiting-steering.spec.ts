import { randomUUID } from "node:crypto";
import { existsSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Page } from "@playwright/test";
import {
  test,
  expect,
  assistantText,
  enterSession,
  sendMessage,
  steerMessage,
} from "./fixtures";

// Copilot excluded: Copilot does not steer an active turn. agy excluded: it
// declares toolCallWaitUnbounded = false, so no turn is ever steered while
// blocked in Task or Ask. harness/agy-steering.test.ts covers agy steering.
test(
  "steering preserves waiting during Task",
  { tag: ["@no-copilot", "@no-agy"] },
  async ({ page, backend }) => {
    const releasePath = join(backend.wsDir, `waiting-steering-${randomUUID()}`);
    try {
      await expectWaitingAfterSteering(
        { page },
        `call task research run command with timeout 600000 until test -f '${releasePath}'; do sleep 0.1; done`,
        1,
        null,
        () => () => writeFileSync(releasePath, ""),
      );
    } finally {
      rmSync(releasePath, { force: true });
    }
  },
);

// Copilot excluded: Copilot does not steer an active turn. agy excluded: it
// declares toolCallWaitUnbounded = false, so no turn is ever steered while
// blocked in Task or Ask. harness/agy-steering.test.ts covers agy steering.
test(
  "steering preserves waiting during Ask",
  { tag: ["@no-copilot", "@no-agy"] },
  async ({ page }) => {
    await expectWaitingAfterSteering(
      { page },
      "call task research call ask hold for an answer",
      2,
      1,
      async () => {
        await page.locator('.sidebar-item[data-tid="1"]').click();
        const qid = page
          .locator(".cydo-task-spec:visible", { hasText: "hold for an answer" })
          .locator(".tool-input-field", { hasText: /^qid:\s*\d+$/ })
          .locator(".field-value");
        let questionId: string | undefined;
        await expect
          .poll(async () => {
            questionId = (await qid.textContent())?.trim();
            return questionId;
          })
          .toMatch(/^\d+$/);
        await expect(assistantText(page, /^Done\.$/)).toBeVisible();
        return () => sendMessage(page, `call answer ${questionId} continue`);
      },
    );
  },
);

type Release = () => void | Promise<void>;

async function expectWaitingAfterSteering(
  { page }: { page: Page },
  prompt: string,
  tid: number,
  returnTo: number | null,
  prepareRelease: () => Release | Promise<Release>,
) {
  const statuses: string[] = [];
  const hints: { from: number; to: number }[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === tid
      )
        statuses.push(frame.task.status);
      if (frame.type === "focus_hint")
        hints.push({ from: frame.from_tid, to: frame.to_tid });
    });
  });

  const returnHint = (since: number) =>
    expect
      .poll(() =>
        hints
          .slice(since)
          .some((hint) => hint.from === tid && hint.to === returnTo),
      )
      .toBe(true);

  await enterSession(page);
  await sendMessage(page, prompt);
  const task = page.locator(`.sidebar-item[data-tid="${tid}"]`);
  const icon = task.locator(".task-type-icon");
  const returnTask = page.locator(`.sidebar-item[data-tid="${returnTo}"]`);
  await expect(icon).toHaveClass(/\bwaiting\b/);
  if (returnTo !== null) {
    // Rendering the child's waiting state has already applied the earlier
    // launch hint to the child. The Ask hint must move focus back.
    await returnHint(0);
    await expect(returnTask).toHaveClass(/\bactive\b/);
  }
  await task.click();
  await expect(task).toHaveClass(/\bactive\b/);

  const beforeSteer = statuses.length;
  const marker = `waiting-steering-consumed-${randomUUID()}`;
  const steer = `reply with "${marker}"`;
  await steerMessage(page, steer);
  const row = page.locator(".user-message:visible:not(.ack-4)", {
    hasText: steer,
  });
  await expect(row).toBeVisible();

  expect.soft(await icon.getAttribute("class")).toMatch(/\bwaiting\b/);
  expect(statuses.slice(beforeSteer)).not.toContain("active");

  const release = await prepareRelease();
  const beforeRelease = statuses.length;
  const hintsBeforeRelease = hints.length;
  expect(statuses.slice(beforeSteer, beforeRelease)).not.toContain("active");
  await release();
  await expect.poll(() => statuses.slice(beforeRelease)).toContain("active");
  if (returnTo !== null) {
    // Batch delivery sends a return hint that can undo a click on the child.
    await returnHint(hintsBeforeRelease);
    await expect(returnTask).toHaveClass(/\bactive\b/);
    // The parent can still be selected before the Answer hint is applied.
    // Its second Done follows batch delivery and the return hint in the queue.
    await expect(assistantText(page, /^Done\.$/)).toHaveCount(2);
  }
  await task.click();
  await expect(task).toHaveClass(/\bactive\b/);
  await expect(assistantText(page, marker)).toBeVisible();
}

// The agy carrier returns immediately. Steer during a native command to
// preserve the browser's raw source coverage of an overlapping ACP prompt.
test(
  "agy steering exposes the overlapping prompt and result",
  { tag: "@agy-only" },
  async ({ page, backend }) => {
    const started = join(backend.wsDir, `agy-steer-started-${randomUUID()}`);
    const release = `${started}.release`;
    await enterSession(page);
    try {
      await sendMessage(
        page,
        `run command with timeout 600000 touch '${started}' && until test -f '${release}'; do sleep 0.1; done`,
      );
      await expect.poll(() => existsSync(started)).toBe(true);
      const steer = 'reply with "agy raw steer"';
      await steerMessage(page, steer);
      const row = page.locator(".user-message:visible:not(.ack-4)", {
        hasText: steer,
      });
      await expect(row).toBeVisible();
      writeFileSync(release, "");
      const message = page.locator(".message-wrapper", { has: row });
      const id = await message.getAttribute("id");
      const wrapper = page.locator(`[id=${JSON.stringify(id)}]`);
      const sourceButton = wrapper.getByTitle("View source");
      await sourceButton.press("Enter");
      const source = wrapper.locator(".source-event").filter({
        has: page.locator(".source-event-detail", {
          hasText: /^user_message$/,
        }),
      });
      await source.locator(".source-event-header").click();
      await source.getByRole("button", { name: "Raw", exact: true }).click();
      await expect(async () => {
        const raw = JSON.parse((await source.locator("pre").textContent())!);
        expect(raw).toMatchObject([
          {
            jsonrpc: "2.0",
            method: "session/prompt",
            params: {
              prompt: expect.arrayContaining([
                expect.objectContaining({ type: "text", text: steer }),
              ]),
            },
          },
          {
            jsonrpc: "2.0",
            id: expect.any(Number),
            result: { stopReason: "end_turn" },
          },
        ]);
      }).toPass();
      await sourceButton.press("Enter");
    } finally {
      writeFileSync(release, "");
    }
  },
);
