import { existsSync, readFileSync } from "fs";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
} from "./fixtures";

type CaptureRecord = {
  model: string;
  userText: string | null;
  stream?: boolean;
  lastUserTextBlocks?: string[];
  effort?: string | null;
  reasoningEffort?: string | null;
};

function readRequests(path: string): CaptureRecord[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as CaptureRecord);
}

// Copilot cannot switch models in a running session.
// Pi does not support live model switching.
test(
  "uses the live model and effort on subsequent turns and after resume",
  { tag: ["@no-copilot", "@no-pi"] },
  async ({ page, agentType }) => {
    const claude = agentType === "claude";
    const model = claude ? "claude-opus-4-8" : "gpt-5.3-codex";
    const effort = "low";
    const captureEnv = claude
      ? "MOCK_ANTHROPIC_CAPTURE"
      : "MOCK_OPENAI_CAPTURE";
    const capturePath = process.env[captureEnv];
    if (!capturePath) throw new Error(`${captureEnv} is unset`);
    const timeout = responseTimeout(agentType);
    const bar = page.locator(".task-bar:visible");
    const bannerModel = bar.locator(".banner-model");
    const toggle = taskDetailsToggle(bar);
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    const sendAndWait = async (prompt: string) => {
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
    };
    const expectSwitchedRequest = async (prompt: string) => {
      const offset = readRequests(capturePath).length;
      await sendAndWait(prompt);
      // Title and suggestion one-shots quote prompts inside their instructions.
      const request = readRequests(capturePath)
        .slice(offset)
        .find((record) =>
          claude
            ? record.stream === true &&
              record.lastUserTextBlocks?.includes(prompt)
            : record.userText === prompt,
        );
      expect(request, `conversation request for "${prompt}"`).toMatchObject(
        claude ? { model, effort } : { model, reasoningEffort: effort },
      );
    };

    const first = "Live switch baseline turn A";
    const offset = readRequests(capturePath).length;
    await enterSession(page);
    await toggle.click();
    await panel.getByLabel("Effort", { exact: true }).fill("high");
    await toggle.click();
    await sendAndWait(first);
    const baseline = readRequests(capturePath)
      .slice(offset)
      .find(
        ({ userText, stream }) =>
          (!claude || stream === true) &&
          userText?.startsWith("[SYSTEM: Session start:") &&
          userText.includes(first),
      );
    expect(baseline).toBeDefined();
    expect(claude ? baseline?.effort : baseline?.reasoningEffort).toBe("high");
    await expect(bannerModel).toBeVisible();
    await expect(bannerModel).not.toHaveText(model);

    await toggle.click();
    await panel
      .getByRole("combobox", { name: "Model", exact: true })
      .selectOption("custom");
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    await custom.fill(model);
    await custom.press("Enter");
    await expect(bannerModel).toHaveText(model, { timeout });

    const effortInput = panel.getByLabel("Effort", { exact: true });
    await effortInput.fill(effort);
    await effortInput.press("Enter");
    await expect(
      panel.getByRole("button", { name: "Reset Effort", exact: true }),
    ).toBeVisible();
    await expect(effortInput).toBeEnabled();
    const resetEffort = panel.getByRole("button", {
      name: "Reset Effort",
      exact: true,
    });
    await expect(resetEffort).toBeEnabled();
    await resetEffort.click();
    await expect(
      panel.getByRole("alert").filter({ hasText: "Effort can't be cleared" }),
    ).toBeVisible({ timeout });
    await expect(effortInput).toHaveValue(effort);
    await toggle.click();
    await expect(panel).toBeHidden();
    if (claude) {
      await expect(page.locator(".command-output:visible")).toContainText(
        "Set model to `" + model + "`",
      );
      await expect(
        page.locator(".user-message:visible", { hasText: "Set model to" }),
      ).toHaveCount(0);
    }

    const second = "Live switched turn B";
    await expectSwitchedRequest(second);
    if (claude) {
      const sentinel = "Literal user text sentinel";
      const literal =
        "<local-command-stdout>" + sentinel + "</local-command-stdout>";
      const literalOffset = readRequests(capturePath).length;
      const prompts = page.locator(".user-message:visible");
      const literalPrompt = prompts.filter({ hasText: literal });
      const literalOutput = page.locator(".command-output:visible").filter({
        hasText: sentinel,
      });
      await sendMessage(page, literal);
      await expect
        .poll(
          () =>
            readRequests(capturePath)
              .slice(literalOffset)
              .some(
                (record) =>
                  record.stream &&
                  record.userText === literal &&
                  record.lastUserTextBlocks?.includes(literal),
              ),
          { timeout },
        )
        .toBe(true);
      await expect(assistantText(page, sentinel)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      await expect(literalPrompt).toHaveCount(1);
      await expect(literalOutput).toHaveCount(0);

      await page.reload();
      await expect(literalPrompt).toHaveCount(1, { timeout });
      await expect(literalOutput).toHaveCount(0);
      await expect(prompts.filter({ hasText: first })).toBeVisible({ timeout });
      await expect(prompts.filter({ hasText: second })).toBeVisible({
        timeout,
      });
      await expect(page.locator(".command-output:visible")).toContainText(
        "Set model to `" + model + "`",
        { timeout },
      );
    }
    await expectSwitchedRequest("Live inherited turn C");

    await bar.getByRole("button", { name: "Kill", exact: true }).click();
    await bar.getByRole("button", { name: "Resume", exact: true }).click();
    await expectSwitchedRequest("Live resumed turn D");
  },
);
