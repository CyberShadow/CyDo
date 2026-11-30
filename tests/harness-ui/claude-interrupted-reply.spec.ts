import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  endSession,
  responseTimeout,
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
        const result = page.locator(
          ".result-divider.result-success, .result-divider.result-error, .result-message",
        );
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
          const toggle = bar.getByRole("button", {
            name: "Task details",
            exact: true,
          });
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
        await expect(
          assistantText(page, answer),
          `${scenario} reply live`,
        ).toHaveCount(1, { timeout: 1_000 });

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
        await page.reload();
        await expect(assistantText(page, "streamed-follow-up")).toHaveCount(1);
        await expect(abandoned).toHaveCount(0);
        await expect(
          assistantText(page, answer),
          `${scenario} reply after reload`,
        ).toHaveCount(1, { timeout: 1_000 });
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
