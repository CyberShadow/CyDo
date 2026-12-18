import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import {
  codexUsageLimits,
  codexUsageRequests,
  codexUsageWindow,
  configureOAuth,
  hasUncappedCodexAccountReply,
  setCodexUsage,
  setUsage,
  writeCodexChatgptProfile,
} from "../lib/plan-usage";

const workspaceConfig = `workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;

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
    (task) => task.alive && Boolean(task.usageAgent),
  );
  const agent = client.tasks.get(tid)?.usageAgent;
  assert.ok(agent);
  return agent;
}

// Claude needs a malformed OAuth window and Codex propagates a ChatGPT HTTP error.
harnessTest(
  "usage refresh failures are shown until the next successful refresh",
  {
    only: ["claude", "codex"],
    because: "Uses the Claude and Codex authenticated plan usage endpoints",
    cydoConfig: (agentType) => `${workspaceConfig}agents:
  ${agentType}:
    usage_polling_period: {turns: 1}
`,
    backendEnv: {
      ANTHROPIC_API_KEY: "",
      OPENAI_API_KEY: "",
      CLAUDE_CODE_OAUTH_TOKEN: "",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
      HTTPS_PROXY: "http://127.0.0.1:9000",
      NODE_TLS_REJECT_UNAUTHORIZED: "0",
    },
  },
  async ({ client, agentType, backend }) => {
    const isClaude = agentType === "claude";
    const rowId = isClaude ? "five_hour" : "codex:primary";
    const failure = isClaude
      ? "missing resets_at"
      : "failed to fetch codex rate limits";
    if (isClaude) {
      configureOAuth(backend.env.CLAUDE_CONFIG_DIR!);
      await setUsage({ five_hour: { utilization: 5 } });
    } else {
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
      await setCodexUsage({ error: "Usage temporarily unavailable" }, 500);
    }

    const tid = await client.createTask(agentType, "hello");
    const agent = await waitForSuccessfulTurn(client, tid);
    await client.waitFor("usage refresh failure for the active agent", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === agent &&
          frame.error?.includes(failure),
      ),
    );
    const view = await taskView(client, tid);
    const error = view.locator(".sidebar-account .account-usage-error");
    await expect(error).toContainText("usage unavailable");

    if (isClaude) {
      await setUsage({ five_hour: { utilization: 5 } }, 18_000);
    } else {
      await setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(codexUsageWindow(5, 300)),
        credits: null,
        additional_rate_limits: null,
      });
    }
    const secondTurn = client.frames.length;
    client.sendMessage(tid, "hello again");
    await waitForSuccessfulTurn(client, tid, secondTurn);
    await client.waitFor("recovered 5% usage without an error", () =>
      client.frames
        .slice(secondTurn)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "agent_usage" &&
            frame.agent === agent &&
            frame.error === undefined &&
            frame.rows.some(
              (row) => row.id === rowId && row.measure.utilization === 5,
            ),
        ),
    );
    await expect(error).toHaveCount(0);
    await expect(view.locator(".account-usage-value")).toHaveText("5%");
  },
);

const backendLog = "/tmp/cydo-usage-errors-backend.log";

// Claude and Codex both have API-key modes without plan rate limits.
harnessTest(
  "sessions without a usage cap show no usage and no error",
  {
    only: ["claude", "codex"],
    because: "Exercises API-key usage handling on Claude and Codex",
    cydoConfig: (agentType) => `${workspaceConfig}log_level: trace
agents:
  ${agentType}:
    driver: ${agentType}
`,
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    assert.ok(
      backend.env[
        agentType === "claude" ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY"
      ],
    );
    writeFileSync(backendLog, "");
    const tid = await client.createTask(agentType, "hello");
    const agent = await waitForSuccessfulTurn(client, tid);
    const secondTurn = client.frames.length;
    client.sendMessage(tid, "hello again");
    await waitForSuccessfulTurn(client, tid, secondTurn);

    if (agentType === "claude") {
      // Observe all three replies before asserting that nothing was published.
      await client.waitFor("three uncapped Claude usage replies", () => {
        const replies = readBackendLog(backendLog).match(
          /\[claude\] < .*"rate_limits_available"\s*:\s*false/g,
        );
        return (replies?.length ?? 0) >= 3;
      });
    } else {
      await client.waitFor("uncapped Codex account reply", () =>
        hasUncappedCodexAccountReply(readBackendLog(backendLog)),
      );
      assert.equal(await codexUsageRequests(), 0);
    }
    await client.reloadHistory(tid);
    assert.ok(
      !readFileSync(backendLog, "utf8").includes(
        `Plan usage refresh for ${agent}:`,
      ),
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === agent,
      ),
    );
    await expect((await taskView(client, tid)).locator(".sidebar-account")).toHaveCount(
      0,
    );
  },
);
