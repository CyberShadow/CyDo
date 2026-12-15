import {
  test,
  expect,
  activeStatusBand,
  enterSession,
  flushRendering,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

test("sidebar re-renders are bounded during agent streaming", async ({
  page,
  agentType,
}) => {
  // Count renders of the named inner Sidebar component through Preact's
  // render hook. The memo wrapper has a different name.
  await page.addInitScript(() => {
    const tracker = {
      active: false,
      sidebarRenders: 0,
      renderLog: [] as Array<{ changedProps: string[] }>,
      lastProps: null as Record<string, unknown> | null,
    };
    (window as any).__renderTracker = tracker;

    const install = () => {
      const opts = (window as any).__preactOptions;
      if (!opts) {
        requestAnimationFrame(install);
        return;
      }
      const prev = opts.__r;
      opts.__r = (vnode: any) => {
        if (tracker.active) {
          const props = vnode?.props;
          const type = vnode?.type;
          if (type?.name === "Sidebar" || type?.name === "Sidebar2") {
            tracker.sidebarRenders++;
            const changedProps: string[] = [];
            if (tracker.lastProps) {
              for (const k of new Set([
                ...Object.keys(tracker.lastProps),
                ...Object.keys(props ?? {}),
              ])) {
                if (tracker.lastProps[k] !== (props as any)[k]) {
                  changedProps.push(k);
                }
              }
            } else {
              changedProps.push("(first render)");
            }
            tracker.renderLog.push({ changedProps });
            tracker.lastProps = { ...props };
          }
        }
        if (prev) prev(vnode);
      };
    };
    install();
  });

  const timeout = responseTimeout(agentType);

  await enterSession(page);

  // Warm-up turn so the task already has hasMessages=true before the
  // measured workload, removing one expected sidebar transition.
  await sendMessage(page, 'reply with "warmup"');
  await expect(assistantText(page, "warmup")).toBeVisible({ timeout });
  await expect(page.locator(".assistant-message.streaming")).toHaveCount(0, {
    timeout,
  });

  // Activate render tracking.
  await page.evaluate(() => {
    const t = (window as any).__renderTracker;
    t.sidebarRenders = 0;
    t.renderLog = [];
    t.lastProps = null;
    t.active = true;
  });

  // Workload: a tool-call message produces a stream of incremental events
  // (token deltas, tool calls, results, more tokens, status flips), each
  // publishing task state through the manager.
  await sendMessage(page, "run command echo sidebar-rerender");
  await expect(
    page.locator(".tool-result", { hasText: "sidebar-rerender" }),
  ).toBeVisible({ timeout });
  await expect(assistantText(page, "Done.")).toBeVisible({ timeout });
  await expect(page.locator(".assistant-message.streaming")).toHaveCount(0, {
    timeout,
  });
  await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle", {
    timeout,
  });
  await flushRendering(page);

  const result = await page.evaluate(() => {
    const t = (window as any).__renderTracker;
    t.active = false;
    return {
      renders: t.sidebarRenders as number,
      log: t.renderLog as Array<{ changedProps: string[] }>,
    };
  });

  // Require a render to validate the component-name fingerprint.
  expect(
    result.renders,
    "No Sidebar renders matched the component-name fingerprint during the workload.",
  ).toBeGreaterThan(0);

  // BOUND derived empirically. One tool-call turn (after warm-up) produces:
  //   - sidebar and attention index transitions ~4
  //   - internal-state renders: Sidebar's own glowAbove/glowBelow ~4
  // Observed floor: 8. BOUND adds comfortable headroom above that.
  const BOUND = 12;
  const logStr = result.log
    .map((e, i) => `${i}: [${e.changedProps.join(",")}]`)
    .join("\n  ");
  expect(
    result.renders,
    `${result.renders} Sidebar re-renders during a single tool-call turn; ` +
      `expected ≤ ${BOUND}. Memo may have lost stability on a prop.\n` +
      `Render log:\n  ${logStr}`,
  ).toBeLessThanOrEqual(BOUND);
});
