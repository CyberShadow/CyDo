import { spawnSync } from "node:child_process";
import type { TaskMessage } from "../../web/src/protocol";
import {
  activeStatusBand,
  assistantText,
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

const config = `default_agent: agy
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;

// Exercises the real Antigravity worker's liveness check in a bwrap PID namespace.
test(
  "Antigravity keeps its sandboxed worker after an idle pause",
  { tag: "@agy-only" },
  async ({ page, agentType }) => {
    const events: TaskMessage[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.event && typeof frame.tid === "number") events.push(frame);
      });
    });

    const timeout = responseTimeout(agentType);
    await enterSession(page);
    await sendMessage(
      page,
      "run command grep -zFxq sandbox-init /proc/1/cmdline && printf %s namespace-init-confirmed",
    );
    await expect(page.locator(".tool-result-container")).toContainText(
      "namespace-init-confirmed",
      { timeout },
    );
    await expect(activeStatusBand(page)).toHaveAttribute(
      "data-status",
      "idle",
      {
        timeout,
      },
    );

    const tid = currentTaskTid(page);
    // Antigravity first checks its parent after two seconds.
    // Kept window: the 2s parent-liveness timer inside bwrap (8a33450ad) is invisible unless it fails, which the follow-up observes positively.
    await new Promise((resolve) => setTimeout(resolve, 3_000));
    await sendMessage(
      page,
      'Please reply with "sandboxed idle follow-up succeeded"',
    );
    await expect(
      assistantText(page, "sandboxed idle follow-up succeeded"),
    ).toBeVisible({
      timeout,
    });
    await expect
      .poll(
        () =>
          events.some(
            ({ tid: eventTid, event }) =>
              eventTid === tid &&
              event.type === "turn/result" &&
              event.result === "sandboxed idle follow-up succeeded",
          ),
        { timeout },
      )
      .toBe(true);
    const types = events
      .filter((frame) => frame.tid === tid)
      .map(({ event }) => event.type);
    expect(types).not.toContain("process/exit");
    expect(types.filter((type) => type === "session/init")).toHaveLength(1);
  },
);

test.describe("global auto mode", () => {
  test.use({
    cydoConfig: `${config}permissions:
  auto_mode: true
`,
  });

  // Exercises Antigravity's native command permission under the default policy.
  test(
    "Antigravity runs a native command without prompting",
    { tag: "@agy-only" },
    async ({ page, agentType }) => {
      const prompts: unknown[] = [];
      page.on("websocket", (ws) => {
        ws.on("framereceived", ({ payload }) => {
          const frame = JSON.parse(payload.toString());
          if (frame.type === "permission_prompt" && frame.tool_use_id)
            prompts.push(frame);
        });
      });

      await enterSession(page);
      await sendMessage(
        page,
        "run command printf %s agy-default-policy-command-ran",
      );
      await expect(page.locator(".tool-result-container")).toContainText(
        "agy-default-policy-command-ran",
        { timeout: responseTimeout(agentType) },
      );
      expect(prompts).toEqual([]);
    },
  );
});

test.describe("explicit executable override", () => {
  const executable = "/cydo-test-missing/agy";
  test.use({ backendEnv: { CYDO_AGY_BIN: executable } });

  // Exercises Antigravity's executable override with the pinned CLI on PATH.
  test(
    "Antigravity reports the missing override even when agy is on PATH",
    { tag: "@agy-only" },
    async ({ page, backend }) => {
      const lookup = spawnSync("sh", ["-c", "command -v agy"], {
        env: backend.env,
      });
      expect(lookup.status).toBe(0);
      await enterSession(page);
      const prompt = 'Please reply with "unexpected PATH fallback"';
      await sendMessage(page, prompt);
      await expect(page.locator(".welcome-prompt [role='alert']")).toContainText(
        "Failed to execute `" + executable + "`: No such file or directory",
      );
      await expect(page.locator(".input-textarea:visible")).toHaveValue(prompt);
    },
  );
});
