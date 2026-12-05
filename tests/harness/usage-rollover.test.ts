import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";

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

    const response = await fetch("http://127.0.0.1:9000/api/claude-usage", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        status: 200,
        body: { five_hour: { utilization: 94 } },
        fiveHourResetAfterSeconds: 5,
      }),
    });
    assert.equal(response.status, 204);

    await client.createTask(agentType, "hello");
    const initialIndex = await client.waitFor("94% five-hour usage", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.limits.five_hour?.utilization === 94 &&
          frame.limits.five_hour.resetsAt !== undefined,
      );
      return index === -1 ? undefined : index;
    });
    const initial = client.frames[initialIndex];
    assert.ok(initial && "type" in initial && initial.type === "agent_usage");

    const resetsAt = initial.limits.five_hour?.resetsAt;
    assert.ok(resetsAt !== undefined);

    await client.waitFor("five-hour usage becomes unknown after reset", () =>
      client.frames
        .slice(initialIndex + 1)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "agent_usage" &&
            frame.profile === initial.profile &&
            frame.updated_at === initial.updated_at &&
            frame.limits.five_hour?.resetsAt === resetsAt &&
            frame.limits.five_hour.utilization === undefined,
        ),
    );
  },
);
