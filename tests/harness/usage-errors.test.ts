import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

const workspaceConfig = `workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;

async function setUsage(body: object, fiveHourResetAfterSeconds?: number) {
  const response = await fetch("http://127.0.0.1:9000/api/claude-usage", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ status: 200, body, fiveHourResetAfterSeconds }),
  });
  assert.equal(response.status, 204);
}

async function waitForSuccessfulTurn(
  client: HarnessClient,
  tid: number,
  since = 0,
) {
  const result = await client.waitFor("turn result", () =>
    client.frames
      .slice(since)
      .find(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      ),
  );
  assert.ok("event" in result && result.event.type === "turn/result");
  assert.ok(!result.event.is_error, JSON.stringify(result.event));
  await client.waitForTurnIdle(
    tid,
    undefined,
    (task) => task.alive && Boolean(task.usageProfile),
  );
  const profile = client.tasks.get(tid)?.usageProfile;
  assert.ok(profile);
  return profile;
}

// The pinned Claude CLI passes a usage window missing its reset through to CyDo.
harnessTest(
  "usage refresh failures are shown until the next successful refresh",
  {
    only: ["claude"],
    because: "Uses Claude OAuth usage and its missing reset conversion error",
    cydoConfig: `${workspaceConfig}agents:
  claude:
    usage_polling_period: {turns: 1}
`,
    backendEnv: {
      ANTHROPIC_API_KEY: "",
      CLAUDE_CODE_OAUTH_TOKEN: "",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
      HTTPS_PROXY: "http://127.0.0.1:9000",
      NODE_TLS_REJECT_UNAUTHORIZED: "0",
    },
  },
  async ({ client, agentType, backend }) => {
    writeFileSync(
      join(backend.env.CLAUDE_CONFIG_DIR!, ".credentials.json"),
      JSON.stringify({
        claudeAiOauth: {
          accessToken: "fake",
          refreshToken: "fake",
          expiresAt: Date.now() + 86_400_000,
          scopes: ["user:profile", "user:inference"],
          subscriptionType: "max",
          rateLimitTier: "default_claude_max_20x",
        },
      }),
    );
    await setUsage({ five_hour: { utilization: 5 } });

    const tid = await client.createTask(agentType, "hello");
    const profile = await waitForSuccessfulTurn(client, tid);
    await client.waitFor("usage refresh failure for the active profile", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === profile &&
          frame.error?.includes("missing resets_at"),
      ),
    );
    const view = taskView(client, tid);
    const error = view.locator(".sidebar-account .account-usage-error");
    await expect(error).toContainText("usage unavailable");

    await setUsage({ five_hour: { utilization: 5 } }, 18_000);
    const secondTurn = client.frames.length;
    client.sendMessage(tid, "hello again");
    await waitForSuccessfulTurn(client, tid, secondTurn);
    await client.waitFor("recovered 5% usage without an error", () =>
      client.frames.slice(secondTurn).some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === profile &&
          frame.error === undefined &&
          frame.rows.some(
            (row) => row.id === "five_hour" && row.measure.utilization === 5,
          ),
      ),
    );
    await expect(error).toHaveCount(0);
    await expect(view.locator(".account-usage-value")).toHaveText("5%");
  },
);

const backendLog = "/tmp/cydo-usage-errors-backend.log";

// Claude's API-key get_usage replies indicate that plan rate limits do not apply.
harnessTest(
  "sessions without a usage cap show no usage and no error",
  {
    only: ["claude"],
    because: "Exercises Claude's successful API-key usage reply with no cap",
    cydoConfig: `${workspaceConfig}log_level: trace
agents:
  claude:
    driver: claude
`,
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    assert.ok(backend.env.ANTHROPIC_API_KEY);
    writeFileSync(backendLog, "");
    const tid = await client.createTask(agentType, "hello");
    const profile = await waitForSuccessfulTurn(client, tid);
    const secondTurn = client.frames.length;
    client.sendMessage(tid, "hello again");
    await waitForSuccessfulTurn(client, tid, secondTurn);

    // Empty polls emit no usage frame. Observe the actual startup and turn
    // poll replies before asserting that nothing was published.
    await client.waitFor("three uncapped Claude usage replies", () => {
      const replies = readFileSync(backendLog, "utf8").match(
        /\[claude\] < .*"rate_limits_available"\s*:\s*false/g,
      );
      return (replies?.length ?? 0) >= 3;
    });
    await client.reloadHistory(tid);
    assert.ok(
      !readFileSync(backendLog, "utf8").includes(
        `Plan usage refresh for ${profile}:`,
      ),
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === profile,
      ),
    );
    await expect(taskView(client, tid).locator(".sidebar-account")).toHaveCount(0);
  },
);
