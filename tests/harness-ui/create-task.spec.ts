import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

test("CreateTask leaves a draft linked to its creator", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, "call create task Fix the widget|reply with widget-fixed");

  const topLevelTasks = page.locator(".sidebar-item.top-level[data-tid]");
  const draftLabel = page.locator(".sidebar-label", { hasText: /^Fix the widget$/ });
  const draft = topLevelTasks.filter({ has: draftLabel });
  const openTask = page.getByTestId("cydo-create-task-open");
  await expect(openTask.locator(".task-link-title")).toHaveText("Fix the widget", {
    timeout: responseTimeout(agentType),
  });
  await expect(openTask.locator(".task-link-status")).toHaveText("Draft");
  await expect(draft.locator(".task-type-icon")).toHaveClass(/\bdraft\b/);
  await expect(topLevelTasks).toHaveCount(2);
  await expect(openTask).toHaveAttribute("href", (await draft.getAttribute("href"))!);
  await expect(assistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(page.locator(".input-box .btn-stop:visible")).toHaveCount(0);
  await expect(draft).not.toHaveClass(/\bactive\b/);

  const creator = topLevelTasks.filter({ hasNot: draftLabel });
  await expect(creator).toHaveClass(/\bactive\b/);
  const creatorHref = (await creator.getAttribute("href"))!;
  const creatorTid = (await creator.getAttribute("data-tid"))!;

  await openTask.click();
  await expect(draft).toHaveClass(/\bactive\b/);
  await expect(page.locator(".input-textarea:visible")).toHaveValue(
    "reply with widget-fixed\n\n---\n" +
      "This task description was written by another task " +
      `(\`tid\` ${creatorTid}) using mcp__cydo__CreateTask, not by the user.\n`,
  );
  await expect(page.getByTestId("banner-created-by")).toHaveCount(0);
  await page.getByRole("button", { name: "Task details", exact: true }).click();
  const provenance = page
    .getByRole("region", { name: "Task details", exact: true })
    .getByTestId("banner-created-by");
  await expect(provenance).toHaveAttribute("href", creatorHref);
  await expect
    .poll(() =>
      provenance.evaluate((link) => {
        const row = link.closest(".task-panel-row")!;
        const panel = row.closest(".task-panel")!;
        const info = panel.querySelector(".task-panel-info .task-panel-row")!;
        const x = (element: Element) => element.getBoundingClientRect().left;
        return [
          x(row.firstElementChild!) - x(info.firstElementChild!),
          x(link) - x(info.lastElementChild!),
        ];
      }),
    )
    .toEqual([0, 0]);
  if (agentType === "claude") {
    const desktop = page.viewportSize()!;
    await page.setViewportSize({ width: 390, height: 844 });
    const reasons = page.locator(
      ".task-panel .task-settings-check .task-settings-note",
    );
    await expect(reasons).toHaveCount(2);
    const gaps = await reasons.evaluateAll((notes) =>
      notes.map((note) => {
        const row = note.closest(".task-settings-check")!;
        const control = row.querySelector("input")!.getBoundingClientRect();
        const reason = note.getBoundingClientRect();
        const next = row.nextElementSibling!.getBoundingClientRect();
        return { own: reason.top - control.bottom, next: next.top - reason.bottom };
      }),
    );
    for (const gap of gaps) expect(gap.own).toBeLessThan(gap.next);
    await page.setViewportSize(desktop);
  }
  await provenance.click();
  await expect(creator).toHaveClass(/\bactive\b/);
});
