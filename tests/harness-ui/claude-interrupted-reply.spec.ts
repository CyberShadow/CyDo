import type { WebSocket } from "@playwright/test";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  endSession,
  responseTimeout,
  taskDetailsToggle,
  currentTaskTid,
} from "./fixtures";

// Claude-only: interrupts Claude's Anthropic response stream and reloads its transcript.
test(
  "Claude shows replies recovered after a mid-stream disconnect",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    for (const scenario of ["text", "thinking", "tool"]) {
      await test.step(scenario, async () => {
        await enterSession(page);
        await page.locator("button.task-type-row", { hasText: "blank" }).click();
        const resultSelector =
          ".result-divider.result-success, .result-divider.result-error, .result-message";
        const result = page.locator(resultSelector);
        const switchModel = scenario === "thinking";
        if (switchModel) {
          await sendMessage(page, 'Please reply with "BEFORE-SWITCH"');
          await expect(assistantText(page, "BEFORE-SWITCH")).toHaveCount(1, {
            timeout,
          });
          await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
            timeout,
          });
          const bar = page.locator(".task-bar:visible");
          const toggle = taskDetailsToggle(bar);
          const panel = page.getByRole("region", {
            name: "Task details",
            exact: true,
          });
          await toggle.click();
          await panel
            .getByRole("combobox", { name: "Model", exact: true })
            .selectOption("custom");
          const custom = panel.getByRole("textbox", { name: "Custom model" });
          const model = "claude-opus-4-8";
          await custom.fill(model);
          await custom.press("Enter");
          await expect(bar.locator(".banner-model")).toHaveText(model, {
            timeout,
          });
          await toggle.click();
        }

        await sendMessage(page, `interrupted Claude reply ${scenario}`);
        const answer =
          scenario === "tool"
            ? "streamed-after-tool"
            : `fallback-${scenario}-answer`;
        const resultsBeforeFollowUp = switchModel ? 2 : 1;
        await expect(result).toHaveCount(resultsBeforeFollowUp);
        const snapshot = await page.evaluate(
          ({ resultSelector, answer }) => ({
            results: document.querySelectorAll(resultSelector).length,
            replies: Array.from(
              document.querySelectorAll('[data-testid="assistant-text"]'),
            ).filter(
              (element) =>
                element.checkVisibility({ visibilityProperty: true }) &&
                element.textContent?.includes(answer),
            ).length,
          }),
          { resultSelector, answer },
        );
        expect(snapshot, `${scenario} reply live`).toEqual({
          results: resultsBeforeFollowUp,
          replies: 1,
        });

        const abandoned = assistantText(
          page,
          "Abandoned text before disconnect.",
        );
        await expect(abandoned).toHaveCount(0);

        const forkTarget =
          scenario === "tool"
            ? page.locator(".tool-call:visible", {
                hasText: "echo fallback-tool-ran",
              })
            : assistantText(page, answer);
        const wrapper = page.locator(".message-wrapper:visible", {
          has: forkTarget,
        });
        if (scenario === "thinking") {
          await expect(wrapper.locator(".thinking-text")).toContainText(
            "Completed thinking before disconnect.",
          );
        }
        if (scenario === "tool") {
          await expect(forkTarget.locator(".tool-result")).toContainText(
            "fallback-tool-ran",
          );
        }
        await wrapper.hover();
        await expect(wrapper.locator(".fork-btn")).toBeVisible();

        await sendMessage(page, "interrupted Claude reply follow-up");
        await expect(assistantText(page, "streamed-follow-up")).toHaveCount(1);
        await expect(result).toHaveCount(resultsBeforeFollowUp + 1);
        await endSession(page);
        const tid = currentTaskTid(page);
        let replayed = false;
        const observeReload = (socket: WebSocket) => {
          if (new URL(socket.url()).pathname !== "/_/ws") return;
          socket.on("framereceived", ({ payload }) => {
            const frame = JSON.parse(payload.toString());
            if (frame.type === "task_history_end" && frame.tid === tid)
              replayed = true;
          });
        };
        page.on("websocket", observeReload);
        await page.reload();
        await expect.poll(() => replayed).toBe(true);
        page.off("websocket", observeReload);
        await expect(assistantText(page, "streamed-follow-up")).toHaveCount(1);
        await expect(abandoned).toHaveCount(0);
        expect(
          await assistantText(page, answer).count(),
          `${scenario} reply after reload`,
        ).toBe(1);
        if (scenario === "thinking") {
          await expect(wrapper.locator(".thinking-text")).toContainText(
            "Completed thinking before disconnect.",
          );
        }
        if (scenario === "tool") {
          await expect(forkTarget.locator(".tool-result")).toContainText(
            "fallback-tool-ran",
          );
        }
      });
    }
  },
);
