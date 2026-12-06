import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";

const backendEnv = {
  ANTHROPIC_API_KEY: "",
  CLAUDE_CODE_OAUTH_TOKEN: "",
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
  HTTPS_PROXY: "http://127.0.0.1:9000",
  NODE_TLS_REJECT_UNAUTHORIZED: "0",
};

async function configureUsage(
  configDir: string,
  utilization: number,
  fiveHourResetAfterSeconds: number,
) {
  writeFileSync(
    join(configDir, ".credentials.json"),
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

  const response = await fetch("http://127.0.0.1:9000/api/claude-usage", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      status: 200,
      body: { five_hour: { utilization } },
      fiveHourResetAfterSeconds,
    }),
  });
  assert.equal(response.status, 204);
}

// Only Claude reports plan usage.
harnessTest(
  "usage becomes unknown at rollover while idle",
  {
    only: ["claude"],
    because: "Only Claude reports plan usage",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {claude: {usage_polling_period: {timespan: {hours: 1}}}}
`,
    backendEnv,
  },
  async ({ client, agentType, backend }) => {
    await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 94, 10);

    const tid = await client.createTask(agentType, "hello");
    const initialIndex = await client.waitFor("94% five-hour usage", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.windows.some(
            (window) =>
              window.id === "five_hour" &&
              window.utilization === 94 &&
              window.resets_at !== undefined,
          ),
      );
      return index === -1 ? undefined : index;
    });
    const initial = client.frames[initialIndex];
    assert.ok(initial && "type" in initial && initial.type === "agent_usage");

    const resetsAt = initial.windows.find(
      (window) => window.id === "five_hour",
    )?.resets_at;
    assert.ok(typeof resetsAt === "number");

    const resultIndex = await client.waitFor("first turn result", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      );
      return index === -1 ? undefined : index;
    });
    assert.ok(
      Date.now() < resetsAt * 1000,
      "First turn must end before rollover",
    );

    await client.waitFor("five-hour usage becomes unknown after reset", () =>
      client.frames
        .slice(Math.max(initialIndex, resultIndex) + 1)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "agent_usage" &&
            frame.profile === initial.profile &&
            frame.updated_at === initial.updated_at &&
            frame.windows.some(
              (window) =>
                window.id === "five_hour" &&
                window.resets_at === resetsAt &&
                window.utilization === undefined,
            ),
        ),
    );
    assert.ok(
      Date.now() >= resetsAt * 1000,
      "Rollover arrived before its reset",
    );
    assert.ok(
      !client.frames
        .slice(resultIndex + 1)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            (frame.event.type === "turn/working" ||
              frame.event.type === "turn/result"),
        ),
      "Expected rollover without another turn",
    );
  },
);

// Only Claude supports polling plan usage through its live session.
harnessTest(
  "default usage polling reports account usage during the first turn",
  {
    only: ["claude"],
    because: "Only Claude supports polling plan usage",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {claude: {driver: claude}}
`,
    backendEnv,
  },
  async ({ client, agentType, backend }) => {
    await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 37, 18_000);

    // Keep the first turn open so a turn-end poll cannot satisfy the test.
    const tid = await client.createTask(agentType, "run command sleep 5");
    const first = await client.waitFor(
      "startup poll or first turn result",
      () =>
        client.frames.find(
          (frame) =>
            ("type" in frame &&
              frame.type === "agent_usage" &&
              frame.windows.some(
                (window) =>
                  window.id === "five_hour" &&
                  window.scope === "account" &&
                  window.utilization === 37,
              )) ||
            ("event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result"),
        ),
    );
    assert.ok(
      "type" in first && first.type === "agent_usage",
      "Expected polled usage before the first turn result",
    );
  },
);
