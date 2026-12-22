import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { AgentType } from "./agent";

const mockUrl = "http://127.0.0.1:9000";

export function usageHistoryProvider(agentType: AgentType) {
  if (agentType !== "codex") {
    throw new Error(
      `Usage history browser test has no plan profile for ${agentType}`,
    );
  }

  const resetsAt = Math.floor(Date.now() / 1000) + 9_000;
  return {
    backendEnv: { OPENAI_API_KEY: "" },
    prepareProfile(env: NodeJS.ProcessEnv) {
      assert.ok(
        env.CODEX_HOME,
        "Usage history browser test requires CODEX_HOME",
      );
      writeCodexChatgptProfile(env.CODEX_HOME);
    },
    setUtilization(utilization: number) {
      return setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(
          codexUsageWindow(utilization, 300, resetsAt),
        ),
        credits: null,
        additional_rate_limits: null,
      });
    },
  };
}

export async function configureUsage(
  configDir: string,
  utilization: number,
  fiveHourResetAfterSeconds: number,
) {
  configureOAuth(configDir);
  await setUsage({ five_hour: { utilization } }, fiveHourResetAfterSeconds);
}

export function configureOAuth(configDir: string, token = "fake") {
  writeFileSync(
    join(configDir, ".credentials.json"),
    JSON.stringify({
      claudeAiOauth: {
        accessToken: token,
        refreshToken: "fake",
        expiresAt: Date.now() + 86_400_000,
        scopes: ["user:profile", "user:inference"],
        subscriptionType: "max",
        rateLimitTier: "default_claude_max_20x",
      },
    }),
  );
}

export async function setUsage(
  body: object,
  fiveHourResetAfterSeconds?: number,
  token?: string,
) {
  const response = await fetch(`${mockUrl}/api/claude-usage`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      token,
      status: 200,
      body,
      fiveHourResetAfterSeconds,
    }),
  });
  assert.equal(response.status, 204, await response.text());
}

export function writeCodexChatgptProfile(
  codexHome: string,
  token = "cydo-mock-chatgpt-access-token",
) {
  mkdirSync(join(codexHome, "shell_snapshots"), { recursive: true });
  writeFileSync(
    join(codexHome, "config.toml"),
    `model_provider = "cydo-mock"
cli_auth_credentials_store = "file"
approval_policy = "never"
sandbox_mode = "danger-full-access"
chatgpt_base_url = "${mockUrl}/backend-api/"

[model_providers.cydo-mock]
name = "CyDo mock OpenAI"
base_url = "${mockUrl}/v1"
wire_api = "responses"
requires_openai_auth = true
supports_websockets = false
`,
  );
  writeFileSync(
    join(codexHome, "auth.json"),
    JSON.stringify({
      auth_mode: "chatgpt",
      tokens: {
        id_token: "eyJhbGciOiJub25lIn0.e30.mock-signature",
        access_token: token,
        refresh_token: "cydo-mock-chatgpt-refresh-token",
        account_id: "cydo-mock-chatgpt-account",
      },
      last_refresh: new Date().toISOString(),
    }),
  );
}

export async function setCodexUsage(
  body: object,
  status = 200,
  token?: string,
) {
  const response = await fetch(`${mockUrl}/api/codex-usage`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ token, status, body }),
  });
  assert.equal(response.status, 204, await response.text());
}

export async function codexUsageRequests(): Promise<number> {
  const response = await fetch(`${mockUrl}/api/codex-usage/requests`);
  assert.equal(response.status, 200);
  const { requests } = await response.json();
  assert.ok(Number.isInteger(requests) && requests >= 0);
  return requests;
}

export function hasUncappedCodexAccountReply(log: string): boolean {
  const reads = new Set<number>();
  for (const [, direction, payload] of log.matchAll(
    /\[codex\] ([<>]) (\{[^\n]*\})/g,
  )) {
    const message = JSON.parse(payload!);
    if (direction === ">" && message.method === "account/read")
      reads.add(message.id);
    if (
      direction === "<" &&
      reads.has(message.id) &&
      message.result?.account === null
    )
      return true;
  }
  return false;
}

export function codexUsageWindow(
  usedPercent: number,
  durationMins: number,
  resetsAt = 2_000_000_000,
) {
  return {
    used_percent: usedPercent,
    limit_window_seconds: durationMins * 60,
    reset_after_seconds: resetsAt - Math.floor(Date.now() / 1000),
    reset_at: resetsAt,
  };
}

export function codexUsageLimits(
  primary: ReturnType<typeof codexUsageWindow>,
  secondary: ReturnType<typeof codexUsageWindow> | null = null,
) {
  return {
    allowed: true,
    limit_reached: false,
    primary_window: primary,
    secondary_window: secondary,
  };
}
