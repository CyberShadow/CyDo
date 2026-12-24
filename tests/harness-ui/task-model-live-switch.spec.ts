import {
  readMockCapture,
  type MockCaptureApi,
} from "../../web/src/test-support/appendLogs";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "fs";
import { join } from "node:path";
import { writeTestConfig } from "../lib/config";
import {
  waitForTaskAlive,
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
  tools?: { name: string }[];
  lastUserTextBlocks?: string[];
  effort?: string | null;
  reasoningEffort?: string | null;
};

function conversationRequest(
  captureApi: MockCaptureApi,
  offset: number,
  prompt: string,
  agentType: string,
) {
  // Title and suggestion one-shots quote prompts inside their instructions.
  return readMockCapture<CaptureRecord>(captureApi)
    .slice(offset)
    .find((record) => {
      if (agentType === "pi") {
        return (
          record.tools?.length &&
          record.userText
            ?.replace(/\n+\[\/SYSTEM\]\s*$/, "")
            .trimEnd()
            .endsWith(prompt)
        );
      }
      return agentType === "claude"
        ? record.stream === true && record.lastUserTextBlocks?.includes(prompt)
        : record.userText === prompt;
    });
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
    const captureApi: MockCaptureApi = anthropic
      ? "anthropic"
      : agy
        ? "gemini"
        : "openai";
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
      const offset = readMockCapture<CaptureRecord>(captureApi).length;
      await sendAndWait(prompt);
      const request = conversationRequest(
        captureApi,
        offset,
        prompt,
        agentType,
      );
      expect(request, `conversation request for "${prompt}"`).toMatchObject(
        anthropic || agy
          ? { model: expectedModel, effort: expectedEffort }
          : { model: expectedModel, reasoningEffort: expectedEffort },
      );
    };

    if (claude) {
      const projectConfig = "/tmp/cydo-test-workspace/.cydo";
      mkdirSync(projectConfig, { recursive: true });
      writeFileSync(
        join(projectConfig, "task-types.yaml"),
        `task_types:
  conversation:
    model_class: "{{ '' }}"
`,
      );
    }
    const first = "Live switch baseline turn A";
    const offset = readMockCapture<CaptureRecord>(captureApi).length;
    await enterSession(page);
    await toggle.click();
    if (claude || opencode) {
      await panel
        .getByRole("combobox", { name: "Model", exact: true })
        .selectOption("custom");
      await panel
        .getByRole("textbox", { name: "Custom model" })
        .fill(claude ? "claude-sonnet-4-6" : "anthropic/claude-sonnet-4-6");
    }
    await panel.getByLabel("Effort", { exact: true }).fill("high");
    await toggle.click();
    await sendAndWait(first);
    const baseline = readMockCapture<CaptureRecord>(captureApi)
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
    if (opencode) {
      await expect(resetEffort).toBeEnabled();
      // OpenCode can restore the model's default effort. Verify the low
      // override first, so an ignored reset cannot pass the next request.
      await expectRequest("OpenCode live low effort");
      await expect(panel).toBeHidden();
      await toggle.click();
      await resetEffort.click();
      await expect(resetEffort).toHaveCount(0, { timeout });
      await expectRequest("OpenCode live default effort", model, null);
      await expect(panel).toBeHidden();
      await toggle.click();
      await effortInput.fill(effort);
      await effortInput.press("Enter");
      await expect(resetEffort).toBeVisible({ timeout });
    } else {
      await resetEffort.click();
      await expect(panel.getByText("Pending", { exact: true })).toBeVisible({
        timeout,
      });
      await expect(
        panel.getByRole("status").filter({ hasText: "Effort can't be cleared" }),
      ).toBeVisible({ timeout });
      await expect(effortInput).toHaveValue("");
      await expect(resetEffort).toHaveCount(0);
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
      const literalOffset = readMockCapture<CaptureRecord>(captureApi).length;
      const prompts = page.locator(".user-message:visible");
      const literalPrompt = prompts.filter({ hasText: literal });
      const literalOutput = page.locator(".command-output:visible").filter({
        hasText: sentinel,
      });
      await sendMessage(page, literal);
      await expect
        .poll(
          () =>
            readMockCapture<CaptureRecord>(captureApi)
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

    const resume = bar.getByRole("button", { name: "Resume", exact: true });
    await bar.getByRole("button", { name: "End", exact: true }).click();
    await expect(resume).toBeVisible({ timeout });
    await resume.click();
    // Claude 2.1.348 defaults Opus 4.8 to high without --effort.
    // Agy 1.5.31 opens at Neon/high; selecting only Carbon keeps the thought level.
    // Pi uses its native profile's medium effort.
    const resumedEffort = opencode
      ? effort
      : claude || agy
        ? "high"
        : pi
          ? "medium"
          : null;
    await expectRequest("Live resumed turn D", model, resumedEffort);
    if (!opencode) {
      await toggle.click();
      await expect(effortInput).toHaveValue("");
      await expect(resetEffort).toHaveCount(0);
      await toggle.click();
    }
    if (claude) {
      await toggle.click();
      const modelInput = panel.getByRole("combobox", {
        name: "Model",
        exact: true,
      });
      await modelInput.selectOption("default");
      await expect(modelInput).toHaveValue("default", { timeout });
      await toggle.click();
      await expectRequest(
        "Claude turn after Default",
        "claude-opus-5-5",
        "medium",
      );
    }
    if (pi) {
      await bar.getByRole("button", { name: "End", exact: true }).click();
      await waitForTaskAlive(page, false);
      await toggle.click();
      const resetModel = panel.getByRole("button", {
        name: "Reset Model",
        exact: true,
      });
      await resetModel.click();
      await expect(resetModel).toHaveCount(0, { timeout });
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

const carryModels = {
  claude: ["claude-sonnet-4-6", "claude-opus-4-8", "low"],
  codex: ["gpt-5.2-codex", "gpt-5.3-codex", "low"],
  pi: ["anthropic/claude-sonnet-4-6", "anthropic/claude-opus-4-6", "low"],
  opencode: ["anthropic/claude-sonnet-4-6", "anthropic/claude-opus-4-6", "low"],
  agy: ["gemini-4-carbon", "gemini-4-neon", "medium"],
} as const;

const carryTest = test.extend({
  cydoConfig: async ({ agentType }, use) => {
    const [model, , effort] =
      carryModels[agentType as keyof typeof carryModels];
    await use(`default_agent: ${agentType}
agents:
  ${agentType}:
    driver: ${agentType}
    model_aliases:
      large: {model: ${model}, effort: ${effort}}
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`);
  },
});

// Copilot cannot switch models in a running session.
carryTest(
  "keeps the effort in effect across a model switch and a restart",
  { tag: "@no-copilot" },
  async ({ page, agentType, backend }) => {
    const [, model, effort] =
      carryModels[agentType as keyof typeof carryModels];
    const captureApi: MockCaptureApi =
      agentType === "codex"
        ? "openai"
        : agentType === "agy"
          ? "gemini"
          : "anthropic";
    const capturedModel = model.replace(/^anthropic\//, "");
    const timeout = responseTimeout(agentType);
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
    const effortInput = panel.getByLabel("Effort", { exact: true });
    const sendAndWait = async (prompt: string) => {
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
    };
    const expectCarriedEffort = async (prompt: string) => {
      const offset = readMockCapture<CaptureRecord>(captureApi).length;
      await sendAndWait(prompt);
      expect(
        conversationRequest(captureApi, offset, prompt, agentType),
        `conversation request for "${prompt}"`,
      ).toMatchObject(
        agentType === "codex"
          ? { model: capturedModel, reasoningEffort: effort }
          : { model: capturedModel, effort },
      );
    };

    await enterSession(page);
    await toggle.click();
    await modelSelect.selectOption("model:large");
    await toggle.click();
    await sendAndWait("Start with the configured model alias");

    await toggle.click();
    await modelSelect.selectOption("custom");
    const custom = panel.getByRole("textbox", { name: "Custom model" });
    await custom.fill(model);
    await custom.press("Enter");
    await expect(bar.locator(".banner-model")).toHaveText(model, { timeout });
    await expect(panel.getByRole("alert")).toHaveCount(0);
    await expect(effortInput).toHaveValue(effort);
    await expect(
      panel.getByRole("button", { name: "Reset Effort", exact: true }),
    ).toBeVisible();

    await expectCarriedEffort("Use the carried effort after a live switch");

    await backend.restart();
    await page.reload();
    await expect(
      bar.getByRole("button", { name: "End", exact: true }),
    ).toBeVisible({
      timeout,
    });
    await expectCarriedEffort("Use the carried effort after a backend restart");

    await page.reload();
    await toggle.click();
    await expect(effortInput).toHaveValue(effort);
  },
);

// Pi keeps per-model effort defaults in its native profile.
test(
  "Pi uses the same profile effort for Opus on startup, resume, and live switch",
  { tag: "@pi-only" },
  async ({ page, agentType }) => {
    const profile = process.env.PI_CODING_AGENT_DIR;
    const captureApi = "anthropic";
    if (!profile) throw new Error("Pi test environment is unset");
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
      const offset = readMockCapture<CaptureRecord>(captureApi).length;
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      const request = readMockCapture<CaptureRecord>(captureApi)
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
      await waitForTaskAlive(page, false);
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

// Antigravity offers xhigh on Neon and rejects it on Gemini 3.1 Pro.
test(
  "keeps an incompatible model switch pending until choosing a supported effort",
  { tag: "@agy-only" },
  async ({ page, agentType }) => {
    const captureApi = "gemini";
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
    const nextModel = "gemini-3.1-pro";
    const nextEffort = "high";
    const chooseNextModel = async () => {
      await custom.fill(nextModel);
      await custom.press("Enter");
      await expect(
        panel.getByRole("button", { name: "Revert Model" }),
      ).toBeVisible({
        timeout,
      });
    };
    await chooseNextModel();
    const expectRefused = async () => {
      await expect(panel.getByText("Pending", { exact: true })).toBeVisible({
        timeout,
      });
      await expect(
        panel
          .getByRole("status")
          .filter({ hasText: 'Thinking level "xhigh" is not offered' }),
      ).toBeVisible();
      await expect(custom).toHaveValue(nextModel);
      await expect(effortInput).toHaveValue(effort);
      await expect(panel.getByRole("alert")).toHaveCount(0);
      await expect(bar.locator(".banner-model")).toHaveText(model);
    };
    await expectRefused();

    await page.reload();
    await toggle.click();
    await expectRefused();
    await panel.getByRole("button", { name: "Revert Model" }).click();
    await expect(custom).toHaveValue(model);
    await expect(effortInput).toHaveValue(effort);
    await expect(panel.getByText("Pending", { exact: true })).toHaveCount(0);
    await expect(bar.locator(".banner-model")).toHaveText(model);

    await chooseNextModel();
    await effortInput.fill(nextEffort);
    await effortInput.press("Enter");
    await expect(bar.locator(".banner-model")).toHaveText(nextModel, {
      timeout,
    });

    await page.reload();
    await toggle.click();
    await expect(custom).toHaveValue(nextModel);
    await expect(effortInput).toHaveValue(nextEffort);
    await toggle.click();

    const offset = readMockCapture<CaptureRecord>(captureApi).length;
    const prompt = "Live committed model turn";
    await sendMessage(page, prompt);
    await expect(assistantText(page, prompt)).toBeVisible({ timeout });
    expect(
      conversationRequest(captureApi, offset, prompt, agentType),
    ).toMatchObject({
      model: nextModel,
      effort: nextEffort,
    });
  },
);

const liveReloadConfigPath = "/tmp/playwright-home/.config/cydo/config.yaml";

function liveReloadConfig(driver: "claude" | "pi", model: string, effort = "") {
  return `default_agent: ${driver}
agents:
  ${driver}:
    driver: ${driver}
    model_aliases:
      large: {model: ${model}${effort ? `, effort: ${effort}` : ""}}
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;
}

// Pi supports distinct effort defaults for each model in its native profile.
test(
  "Pi alias reload uses the target model's native effort live and after restart",
  { tag: "@pi-only" },
  async ({ page, agentType, backend }) => {
    const profile = process.env.PI_CODING_AGENT_DIR;
    if (!profile) throw new Error("Pi test environment is unset");
    const settings = profile + "/settings.json";
    const original = readFileSync(settings, "utf8");
    const [sonnet, opus] = carryModels.pi;
    const timeout = responseTimeout(agentType);
    const bar = page.locator(".task-bar:visible");
    const turn = async (prompt: string) => {
      const offset = readMockCapture<CaptureRecord>("anthropic").length;
      await sendMessage(page, prompt);
      await expect(assistantText(page, prompt)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      const request = conversationRequest(
        "anthropic",
        offset,
        prompt,
        agentType,
      );
      expect(request, prompt).toBeDefined();
      return { model: request?.model, effort: request?.effort };
    };

    try {
      writeFileSync(
        settings,
        JSON.stringify({
          ...JSON.parse(original),
          defaultProvider: "anthropic",
          defaultModel: sonnet.split("/")[1],
          modelThinkingLevels: { [sonnet]: "high", [opus]: "low" },
        }),
      );
      writeTestConfig(liveReloadConfigPath, liveReloadConfig("pi", sonnet));
      await enterSession(page);
      await expect(await turn("Use the Sonnet profile default")).toEqual({
        model: sonnet.split("/")[1],
        effort: "high",
      });
      writeTestConfig(liveReloadConfigPath, liveReloadConfig("pi", opus));
      await expect(bar.locator(".banner-model")).toHaveText(opus, { timeout });
      const switched = await turn("Use the Opus profile default live");

      await backend.restart();
      await page.reload();
      const resumed = await turn("Use the Opus profile default after restart");
      expect(resumed).toEqual({ model: opus.split("/")[1], effort: "low" });
      expect(switched).toEqual(resumed);
    } finally {
      writeFileSync(settings, original);
    }
  },
);

// Claude reports the result and native command completion separately.
test(
  "Claude applies a waiting alias reload before the next provider request",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const [sonnet, opus] = carryModels.claude;
    const timeout = responseTimeout(agentType);
    const bar = page.locator(".task-bar:visible");
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    const toggle = taskDetailsToggle(bar);

    writeTestConfig(
      liveReloadConfigPath,
      liveReloadConfig("claude", sonnet, "low"),
    );
    await enterSession(page);
    const baseline = "Start Claude on Sonnet with low effort";
    await sendMessage(page, baseline);
    await expect(assistantText(page, baseline)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await expect(bar.locator(".banner-model")).toHaveText(sonnet, { timeout });

    const started = join(backend.wsDir, "claude-model-reload.started");
    const release = started + ".release";
    try {
      await sendMessage(
        page,
        `run command with timeout 600000 touch '${started}' && until test -f '${release}'; do sleep 0.1; done`,
      );
      await expect.poll(() => existsSync(started), { timeout }).toBe(true);
      writeTestConfig(
        liveReloadConfigPath,
        liveReloadConfig("claude", opus, "high"),
      );
      await toggle.click();
      await expect(
        panel
          .getByRole("status")
          .filter({ hasText: "Applies when the current turn ends" }),
      ).toBeVisible({ timeout });
      await toggle.click();
    } finally {
      writeFileSync(release, "");
    }

    await expect(bar.locator(".banner-model")).toHaveText(opus, { timeout });
    const prompt = "Use Claude's reloaded model and effort";
    const offset = readMockCapture<CaptureRecord>("anthropic").length;
    await sendMessage(page, prompt);
    await expect(assistantText(page, prompt)).toBeVisible({ timeout });
    expect(
      conversationRequest("anthropic", offset, prompt, agentType),
    ).toMatchObject({ model: opus, effort: "high" });
  },
);
