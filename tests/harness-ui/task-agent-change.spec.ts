import { readFileSync } from "node:fs";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskDetailsToggle,
  test as base,
  killTask,
} from "./fixtures";

function aliases(agentType: string) {
  return agentType === "claude"
    ? ["claude-sonnet-4-6", "claude-opus-4-8"]
    : agentType === "agy"
      ? ["gemini-4-hydrogen", "gemini-4-carbon"]
      : agentType === "opencode"
        ? ["anthropic/claude-sonnet-4-6", "anthropic/claude-opus-4-6"]
        : ["gpt-5.2-codex", "gpt-5.3-codex"];
}

const test = base.extend({
  cydoConfig: async ({ agentType }, use) => {
    const [original, replacement] = aliases(agentType);
    await use(`default_agent: ${agentType}
agents:
  ${agentType}:
    driver: ${agentType}
    model_aliases:
      large: ${original}
  alternate:
    driver: ${agentType}
    model_aliases:
      large: ${replacement}
  other-driver:
    driver: ${agentType === "claude" ? "codex" : "claude"}
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`);
  },
});

type CaptureRecord = {
  model: string;
  userText: string | null;
  stream?: boolean;
  lastUserTextBlocks?: string[];
  priorUserTextBlocks?: string[];
  threadId?: string | null;
};

// The native-session continuity assertions use the Anthropic and OpenAI capture formats.
// This fixture has no Pi agent aliases for same-session model changes.
test(
  "resumes the same native session using the selected agent's model alias",
  { tag: ["@no-copilot", "@no-pi"] },
  async ({ page, agentType }) => {
    const claude = agentType === "claude";
    const agy = agentType === "agy";
    const opencode = agentType === "opencode";
    const [original, replacement] = aliases(agentType);
    const captureEnv = claude || opencode
      ? "MOCK_ANTHROPIC_CAPTURE"
      : agy
        ? "MOCK_GEMINI_CAPTURE"
        : "MOCK_OPENAI_CAPTURE";
    const capturePath = process.env[captureEnv];
    if (!capturePath) throw new Error(`${captureEnv} is unset`);

    const records = () =>
      readFileSync(capturePath, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as CaptureRecord);

    const timeout = responseTimeout(agentType);
    const first = "Agent change initial turn";
    const second = "Agent change resumed turn";
    const bar = page.locator(".task-bar:visible");
    const toggle = taskDetailsToggle(bar);
    const agent = page
      .getByRole("region", { name: "Task details", exact: true })
      .getByRole("combobox", { name: "Agent", exact: true });

    let writeId: string | undefined;
    let writeResult: { error?: string } | undefined;
    page.on("websocket", (socket) => {
      if (new URL(socket.url()).pathname !== "/_/ws") return;
      socket.on("framesent", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "set_agent_name") writeId = frame.correlation_id;
      });
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (
          frame.type === "task_write_result" &&
          frame.correlation_id === writeId
        ) {
          writeResult = frame;
        }
      });
    });
    await enterSession(page);
    await sendMessage(page, first);
    await expect(assistantText(page, first)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    // The session-start preface distinguishes the first turn from one-shots.
    const initialRequest = records().find(
      ({ userText, stream }) =>
        (!claude || stream === true) &&
        userText?.startsWith("[SYSTEM: Session start:") &&
        userText.includes(first),
    );
    expect(initialRequest?.model).toBe(original.replace(/^anthropic\//, ""));

    await killTask(bar);
    const resume = bar.getByRole("button", { name: "Resume", exact: true });
    await expect(resume).toBeEnabled({ timeout });
    await toggle.click();
    await expect(agent).toHaveValue(agentType);
    expect(
      await agent
        .getByRole("option")
        .evaluateAll((options) =>
          options.map((option) => (option as HTMLOptionElement).value).sort(),
        ),
    ).toEqual(["alternate", agentType].sort());

    await agent.selectOption("alternate");
    await expect.poll(() => writeResult).toBeDefined();
    expect(writeResult?.error).toBeFalsy();
    await expect(agent).toHaveValue("alternate");
    await toggle.click();
    await resume.click();
    await sendMessage(page, second);
    await expect(assistantText(page, second)).toBeVisible({ timeout });

    const resumedRequest = records().find(
      ({ stream, lastUserTextBlocks, userText }) =>
        claude
          ? stream === true && lastUserTextBlocks?.includes(second)
          : userText === second,
    );
    expect(resumedRequest?.model).toBe(replacement.replace(/^anthropic\//, ""));
    if (claude || agy || opencode) {
      expect(resumedRequest?.priorUserTextBlocks).toEqual(
        expect.arrayContaining([expect.stringContaining(first)]),
      );
    } else {
      expect(initialRequest?.threadId).toBeTruthy();
      expect(resumedRequest?.threadId).toBe(initialRequest?.threadId);
    }
    await expect(assistantText(page, first)).toBeVisible();
  },
);
