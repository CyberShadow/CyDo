import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import {
  codexUsageLimits,
  codexUsageRequests,
  codexUsageWindow,
  hasUncappedCodexAccountReply,
  setCodexUsage,
  writeCodexChatgptProfile,
} from "../lib/plan-usage";

const chatgpt = {
  only: ["codex"] as ["codex"],
  backendEnv: { OPENAI_API_KEY: "" },
};

function codexConfig(period: string) {
  return `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {codex: {usage_polling_period: ${period}}}
`;
}

function usageBody(
  rateLimit: ReturnType<typeof codexUsageLimits>,
  additionalRateLimits: object[] | null = null,
) {
  return {
    plan_type: "plus",
    rate_limit: rateLimit,
    credits: null,
    additional_rate_limits: additionalRateLimits,
  };
}

const pollReset = 1_999_999_000;
const pushReset = 2_000_000_000;
const backendLog = "/tmp/cydo-plan-usage-backend.log";
const twoWindows = codexUsageLimits(
  codexUsageWindow(42, 300, pollReset),
  codexUsageWindow(7, 10080, pollReset),
);

async function waitForTurn(client: HarnessClient, tid: number, since = 0) {
  const result = await client.waitFor("Codex turn result", () =>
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
  assert.ok(!result.event.is_error);
  await client.waitForTurnIdle(tid);
}

async function sendTurn(client: HarnessClient, tid: number, prompt: string) {
  const since = client.frames.length;
  client.sendMessage(tid, prompt);
  await waitForTurn(client, tid, since);
}

async function usageProfile(client: HarnessClient, tid: number) {
  return client.waitFor(
    "Codex usage profile",
    () => client.tasks.get(tid)?.usageProfile,
  );
}

async function usageUpdate(client: HarnessClient, profile: string, since = 0) {
  const frame = await client.waitFor("Codex usage update", () =>
    client.frames
      .slice(since)
      .find(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === profile,
      ),
  );
  assert.ok("type" in frame && frame.type === "agent_usage");
  assert.equal(frame.error, undefined);
  return frame;
}

function rowValues(frame: Awaited<ReturnType<typeof usageUpdate>>) {
  return frame.rows.map((row) => [
    row.id,
    row.label,
    row.period_seconds,
    row.measure.utilization,
    row.resets_at,
  ]);
}

// Only Codex uses the ChatGPT rate-limits endpoint with a time-only default.
harnessTest(
  "default Codex usage polls at startup and not at turn completion",
  {
    ...chatgpt,
    because: "Checks the Codex default polling schedule against ChatGPT",
  },
  async ({ client, agentType, backend }) => {
    writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    await setCodexUsage(usageBody(twoWindows));

    const tid = await client.createTask(agentType, "hello");
    const profile = await usageProfile(client, tid);
    assert.deepEqual(rowValues(await usageUpdate(client, profile)), [
      ["codex:primary", "5h", 18_000, 42, pollReset],
      ["codex:secondary", "Week", 604_800, 7, pollReset],
    ]);
    await waitForTurn(client, tid);
    await sendTurn(client, tid, "hello");
    await sendTurn(client, tid, "hello");
    assert.equal(await codexUsageRequests(), 1);
  },
);

// Only Codex turns response headers into account/rateLimits/updated.
harnessTest(
  "weekly-only Codex push supplies usage without polling",
  {
    ...chatgpt,
    because: "Exercises Codex's weekly rate limit in the primary slot",
    cydoConfig: codexConfig("never"),
  },
  async ({ client, agentType, backend }) => {
    writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    const tid = await client.createTask(
      agentType,
      "usage headers fixture codex-week",
    );
    assert.deepEqual(
      rowValues(await usageUpdate(client, await usageProfile(client, tid))),
      [["codex:primary", "Week", 604_800, 70, pushReset]],
    );
    await waitForTurn(client, tid);
    assert.equal(await codexUsageRequests(), 0);
  },
);

// This exercises Codex's sparse rate-limit push after a full account poll.
harnessTest(
  "sparse Codex push preserves the polled weekly window",
  {
    ...chatgpt,
    because: "Combines a Codex account poll with a primary-only push",
  },
  async ({ client, agentType, backend }) => {
    writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    await setCodexUsage(
      usageBody(
        codexUsageLimits(
          codexUsageWindow(41, 240, pollReset),
          codexUsageWindow(7, 10080, pollReset),
        ),
      ),
    );
    const tid = await client.createTask(agentType, "hello");
    const profile = await usageProfile(client, tid);
    const initial = await usageUpdate(client, profile);
    assert.deepEqual(rowValues(initial), [
      ["codex:primary", "4h", 14_400, 41, pollReset],
      ["codex:secondary", "Week", 604_800, 7, pollReset],
    ]);
    await waitForTurn(client, tid);

    const since = client.frames.length;
    await sendTurn(client, tid, "usage headers fixture 5h");
    assert.deepEqual(rowValues(await usageUpdate(client, profile, since)), [
      ["codex:primary", "4h", 14_400, 42, pushReset],
      ["codex:secondary", "Week", 604_800, 7, pollReset],
    ]);
  },
);

// Only Codex reports additional rate-limit families keyed by model slug.
harnessTest(
  "Codex poll filters Spark usage by model and removes it when omitted",
  {
    ...chatgpt,
    because: "Exercises Codex additional rate limits and normal_model_slug",
    cydoConfig: codexConfig("{turns: 1}"),
  },
  async ({ client, agentType, backend }) => {
    writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    const spark = "gpt-5.3-codex-spark";
    await setCodexUsage(
      usageBody(twoWindows, [
        {
          metered_feature: "codex_spark",
          limit_name: "Spark",
          normal_model_slug: spark,
          rate_limit: codexUsageLimits(codexUsageWindow(13, 300)),
        },
      ]),
    );

    const tid = await client.createTask(agentType, "hello");
    const profile = await usageProfile(client, tid);
    const initial = await usageUpdate(client, profile);
    const row = initial.rows.find(({ id }) => id === "codex_spark:primary");
    assert.equal(row?.label, "Spark 5h");
    assert.deepEqual(row.models, [spark]);
    await waitForTurn(client, tid);
    const task = client.tasks.get(tid);
    assert.ok(task?.sessionInfo?.model);
    assert.equal(task.usageModel, task.sessionInfo.model);
    assert.notEqual(task.usageModel, spark);

    const view = taskView(client, tid);
    await expect(view.locator(".account-usage-label")).toHaveCount(2);
    assert.match(
      (await view.locator(".account-usage").getAttribute("title")) ?? "",
      /Other limits: Spark 5h 13%/,
    );

    await setCodexUsage(
      usageBody(
        codexUsageLimits(
          codexUsageWindow(43, 300, pollReset),
          codexUsageWindow(7, 10080, pollReset),
        ),
      ),
    );
    const since = client.frames.length;
    await sendTurn(client, tid, "hello");
    assert.deepEqual(rowValues(await usageUpdate(client, profile, since)), [
      ["codex:primary", "5h", 18_000, 43, pollReset],
      ["codex:secondary", "Week", 604_800, 7, pollReset],
    ]);
  },
);

// Checks Codex's account/read auth gate with the default harness API key.
harnessTest(
  "Codex API-key sessions show neither plan usage nor a usage error",
  {
    only: ["codex"],
    because: "Uses the Codex account auth gate before polling",
    backendLogPath: backendLog,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "hello");
    const profile = await usageProfile(client, tid);
    await waitForTurn(client, tid);
    await sendTurn(client, tid, "hello");

    await client.waitFor("uncapped Codex account reply", () =>
      hasUncappedCodexAccountReply(readFileSync(backendLog, "utf8")),
    );
    assert.equal(await codexUsageRequests(), 0);
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === profile,
      ),
    );
    await expect(taskView(client, tid).locator(".sidebar-account")).toHaveCount(
      0,
    );
  },
);

// Codex suggestions can share the active app-server and quote prior fixture prompts.
harnessTest(
  "Codex suggestions do not replay usage headers from earlier turns",
  {
    ...chatgpt,
    because: "Checks account-wide rate-limit pushes from Codex's shared app-server",
    cydoConfig: `log_level: trace\n${codexConfig("never")}`,
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    const tid = await client.createTask(agentType, "hello");
    await waitForTurn(client, tid);

    await sendTurn(client, tid, "usage headers fixture codex-week");
    const profile = await usageProfile(client, tid);
    assert.deepEqual(rowValues(await usageUpdate(client, profile)), [
      ["codex:primary", "Week", 604_800, 70, pushReset],
    ]);

    const since = client.frames.length;
    const prompt = "usage headers fixture 5h";
    await sendTurn(client, tid, prompt);

    await client.waitFor("suggestion one-shot completion", () => {
      const trace = readFileSync(backendLog, "utf8");
      for (const [, payload] of trace.matchAll(/\[codex\] > (\{[^\n]*\})$/gm)) {
        const rpc = JSON.parse(payload!);
        if (
          rpc.method === "turn/start" &&
          rpc.params.input.some(
            ({ text }: { text?: string }) =>
              text?.startsWith("[SUGGESTION MODE:") &&
              text.includes("usage headers fixture codex-week") &&
              text.includes(prompt),
          )
        ) {
          return trace.includes(
            `"method":"thread/closed","params":{"threadId":"${rpc.params.threadId}"`,
          );
        }
      }
      return false;
    });
    const usage = client.frames.slice(since).flatMap((frame) =>
      "type" in frame && frame.type === "agent_usage" && frame.profile === profile
        ? rowValues(frame)
        : [],
    );
    assert.deepEqual(usage, [["codex:primary", "Week", 604_800, 42, pushReset]]);
    assert.equal(await codexUsageRequests(), 0);
  },
);
