import { existsSync, readFileSync, writeFileSync } from "fs";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test,
  killTask,
} from "./fixtures";

type CaptureRecord = {
  model: string;
  userText: string | null;
  stream?: boolean;
  tools?: { name: string }[];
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
test(
  "uses the live model and effort on subsequent turns and after resume",
  { tag: "@no-copilot" },
  async ({ page, agentType }) => {
    const claude = agentType === "claude";
    const pi = agentType === "pi";
    const agy = agentType === "agy";
    const opencode = agentType === "opencode";
    const anthropic = claude || pi || opencode;
    const model = {
      claude: "claude-opus-4-8",
      codex: "gpt-5.3-codex",
      pi: "claude-opus-4-6",
      agy: "gemini-4-carbon",
      opencode: "claude-opus-4-6",
    }[agentType as "claude" | "codex" | "pi" | "agy" | "opencode"];
    const modelSetting = pi || opencode ? `anthropic/${model}` : model;
    const effort = "low";
    const captureEnv = anthropic
      ? "MOCK_ANTHROPIC_CAPTURE"
      : agy
        ? "MOCK_GEMINI_CAPTURE"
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
    const expectRequest = async (
      prompt: string,
      expectedModel = model,
      expectedEffort: string | null = effort,
    ) => {
      const offset = readRequests(capturePath).length;
      await sendAndWait(prompt);
      // Title and suggestion one-shots quote prompts inside their instructions.
      const request = readRequests(capturePath)
        .slice(offset)
        .find((record) => {
          if (pi) {
            return (
              record.tools?.length &&
              record.userText
                ?.replace(/\n+\[\/SYSTEM\]\s*$/, "")
                .trimEnd()
                .endsWith(prompt)
            );
          }
          return claude
            ? record.stream === true &&
                record.lastUserTextBlocks?.includes(prompt)
            : record.userText === prompt;
        });
      expect(request, `conversation request for "${prompt}"`).toMatchObject(
        anthropic || agy
          ? { model: expectedModel, effort: expectedEffort }
          : { model: expectedModel, reasoningEffort: expectedEffort },
      );
    };

    const first = "Live switch baseline turn A";
    const offset = readRequests(capturePath).length;
    await enterSession(page);
    await toggle.click();
    if (opencode) {
      await panel
        .getByRole("combobox", { name: "Model", exact: true })
        .selectOption("custom");
      await panel.getByRole("textbox", { name: "Custom model" }).fill(
        "anthropic/claude-sonnet-4-6",
      );
    }
    await panel.getByLabel("Effort", { exact: true }).fill("high");
    await toggle.click();
    await sendAndWait(first);
    const baseline = readRequests(capturePath)
      .slice(offset)
      .find(
        ({ userText, stream }) =>
          (!anthropic || stream === true) &&
          userText?.startsWith("[SYSTEM: Session start:") &&
          userText.includes(first),
      );
    expect(baseline).toBeDefined();
    if (pi || opencode) {
      expect(baseline?.model).toBe("claude-sonnet-4-6");
    }
    expect(
      anthropic || agy ? baseline?.effort : baseline?.reasoningEffort,
    ).toBe("high");
    await expect(bannerModel).toBeVisible();
    await expect(bannerModel).not.toHaveText(modelSetting);

    await toggle.click();
    await panel
      .getByRole("combobox", { name: "Model", exact: true })
      .selectOption("custom");
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    await custom.fill(modelSetting);
    await custom.press("Enter");
    await expect(bannerModel).toHaveText(modelSetting, { timeout });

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
    if (opencode) {
      // OpenCode can restore the model's default effort. Verify the low
      // override first, so an ignored reset cannot pass the next request.
      await expectRequest("OpenCode live low effort");
      await expect(panel).toBeHidden();
      await toggle.click();
    }
    await resetEffort.click();
    if (opencode) {
      await expect(resetEffort).toHaveCount(0, { timeout });
      await expectRequest("OpenCode live default effort", model, null);
      await expect(panel).toBeHidden();
      await toggle.click();
      await effortInput.fill(effort);
      await effortInput.press("Enter");
      await expect(resetEffort).toBeVisible({ timeout });
    } else {
      await expect(
        panel.getByRole("alert").filter({ hasText: "Effort can't be cleared" }),
      ).toBeVisible({ timeout });
      await expect(effortInput).toHaveValue(effort);
    }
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
    await expectRequest(second);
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
    await expectRequest("Live inherited turn C");

    await killTask(bar);
    await bar.getByRole("button", { name: "Resume", exact: true }).click();
    await expectRequest("Live resumed turn D");
    if (pi) {
      const resume = bar.getByRole("button", { name: "Resume", exact: true });
      await bar.getByRole("button", { name: "End", exact: true }).click();
      await expect(resume).toBeVisible({ timeout });
      await toggle.click();
      const resetModel = panel.getByRole("button", {
        name: "Reset Model",
        exact: true,
      });
      await resetModel.click();
      await expect(resetModel).toHaveCount(0, { timeout });
      await resetEffort.click();
      await expect(resetEffort).toHaveCount(0, { timeout });
      await toggle.click();
      await resume.click();
      await expectRequest(
        "Turn after clearing Pi overrides",
        "claude-sonnet-4-6",
        "medium",
      );
    }
  },
);

// Pi keeps per-model effort defaults in its native profile.
test(
  "Pi uses the same profile effort for Opus on startup, resume, and live switch",
  { tag: "@pi-only" },
  async ({ page, agentType }) => {
    const profile = process.env.PI_CODING_AGENT_DIR;
    const capturePath = process.env.MOCK_ANTHROPIC_CAPTURE;
    if (!profile || !capturePath)
      throw new Error("Pi test environment is unset");
    const settingsPath = profile + "/settings.json";
    const original = readFileSync(settingsPath, "utf8");
    const sonnet = "claude-sonnet-4-6";
    const opus = "claude-opus-4-6";
    const timeout = responseTimeout(agentType);
    const bar = page.locator(".task-bar:visible");
    const toggle = taskDetailsToggle(bar);
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    const resume = bar.getByRole("button", { name: "Resume", exact: true });
    const chooseModel = async (model: string) => {
      await toggle.click();
      await panel
        .getByRole("combobox", { name: "Model", exact: true })
        .selectOption("custom");
      const custom = panel.getByRole("textbox", { name: "Custom model" });
      await custom.fill("anthropic/" + model);
      await custom.press("Enter");
      await toggle.click();
    };
    const expectTurn = async (prompt: string, model: string) => {
      const offset = readRequests(capturePath).length;
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      const request = readRequests(capturePath)
        .slice(offset)
        .find(
          (record) =>
            record.tools?.length &&
            record.userText
              ?.replace(/\n+\[\/SYSTEM\]\s*$/, "")
              .trimEnd()
              .endsWith(prompt),
        );
      expect(request, prompt).toMatchObject({ model, effort: "high" });
    };
    const end = async () => {
      await bar.getByRole("button", { name: "End", exact: true }).click();
      await expect(resume).toBeVisible({ timeout });
    };

    try {
      writeFileSync(
        settingsPath,
        JSON.stringify({
          ...JSON.parse(original),
          defaultProvider: "anthropic",
          defaultModel: sonnet,
          modelThinkingLevels: { ["anthropic/" + sonnet]: "high" },
        }),
      );
      await enterSession(page);
      await chooseModel(opus);
      await expectTurn("Fresh explicit Opus", opus);
      await end();
      await resume.click();
      await expectTurn("Resumed explicit Opus", opus);

      await chooseModel(sonnet);
      await expect(bar.locator(".banner-model")).toHaveText(
        "anthropic/" + sonnet,
        {
          timeout,
        },
      );
      await chooseModel(opus);
      await expect(bar.locator(".banner-model")).toHaveText(
        "anthropic/" + opus,
        {
          timeout,
        },
      );
      await expectTurn("Live switched Opus", opus);
    } finally {
      writeFileSync(settingsPath, original);
    }
  },
);

// Antigravity rejects Neon's xhigh effort after switching to Gemini 3.1 Pro.
test(
  "restores the live model and effort when the new model rejects the saved effort",
  { tag: "@agy-only" },
  async ({ page, agentType }) => {
    const capturePath = process.env.MOCK_GEMINI_CAPTURE;
    if (!capturePath) throw new Error("MOCK_GEMINI_CAPTURE is unset");
    const timeout = responseTimeout(agentType);
    const model = "gemini-4-neon";
    const effort = "xhigh";
    const bar = page.locator(".task-bar:visible");
    const toggle = taskDetailsToggle(bar);
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    const modelSelect = panel.getByRole("combobox", {
      name: "Model",
      exact: true,
    });
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    const effortInput = panel.getByLabel("Effort", { exact: true });

    await enterSession(page);
    await toggle.click();
    await modelSelect.selectOption("custom");
    await custom.fill(model);
    await custom.press("Enter");
    await effortInput.fill(effort);
    await effortInput.press("Enter");
    await toggle.click();
    const first = "Live restore baseline turn";
    await sendMessage(page, first);
    await expect(assistantText(page, first)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await expect(bar.locator(".banner-model")).toHaveText(model);

    await toggle.click();
    await custom.fill("gemini-3.1-pro");
    await custom.press("Enter");
    await expect(panel.getByRole("alert")).toContainText(
      'Thinking level "xhigh" is not offered',
      { timeout },
    );
    await expect(bar.locator(".banner-model")).toHaveText(model);

    await toggle.click();
    await expect(panel).toBeHidden();
    await page.reload();
    await toggle.click();
    await expect(custom).toHaveValue(model);
    await expect(effortInput).toHaveValue(effort);
    await toggle.click();

    const offset = readRequests(capturePath).length;
    const prompt = "Live restored model turn";
    await sendMessage(page, prompt);
    await expect(assistantText(page, prompt)).toBeVisible({ timeout });
    expect(
      readRequests(capturePath)
        .slice(offset)
        .find((record) => record.userText === prompt),
    ).toMatchObject({ model, effort });
  },
);
