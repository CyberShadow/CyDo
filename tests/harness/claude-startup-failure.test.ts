import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import {
  expectSealedPromptReturn,
  harnessTest,
  sealTaskMessage,
} from "../lib/harness";

const profile = "/tmp/cydo-claude-startup-failure-profile";

// Claude reports its malformed profile in a startup_failure_reason result.
harnessTest(
  "retains a malformed profile refusal after reloading history",
  {
    only: ["claude"],
    because: "Claude-only startup_failure_reason result",
    backendEnv: { CLAUDE_CONFIG_DIR: profile },
  },
  async ({ client, agentType }) => {
    mkdirSync(profile, { recursive: true });
    writeFileSync(
      join(profile, "settings.json"),
      JSON.stringify({
        hasCompletedOnboarding: true,
        theme: "dark",
        skipDangerousModePermissionPrompt: true,
        autoUpdates: false,
      }),
    );
    const configPath = join(profile, ".claude.json");
    writeFileSync(configPath, "{");

    const prompt = "Reply with ready";
    const tid = await client.createTask(agentType);
    const cursor = client.frames.length;
    sealTaskMessage(client, tid, prompt);
    await expectSealedPromptReturn(client, tid, cursor, prompt);
    await client.waitFor("Claude startup failure returns the draft", () => {
      const task = client.tasks.get(tid);
      return (
        task?.status === "pending" &&
        task.serverDraft === prompt &&
        !task.alive &&
        task.error?.includes("config_file_invalid")
      );
    });
    await client.reloadHistory(tid);

    const view = await messageListView(client, tid);
    const result = view.locator(".result-message");
    async function expectRefusal() {
      await expect(result).toHaveCount(1);
      await expect(result.locator(".result-header")).toContainText(
        "Refused to start: config_file_invalid",
      );
      await expect(
        result.locator(".result-meta", { hasText: "Config file:" }),
      ).toContainText(configPath);
      await expect(
        view.getByText("Agent startup failed", { exact: true }),
      ).toHaveCount(0);
    }
    await expectRefusal();
    await client.reloadHistory(tid);
    await expectRefusal();
  },
);
