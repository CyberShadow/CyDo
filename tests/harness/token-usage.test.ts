import assert from "node:assert/strict";
import type { UsageHistoryResponse } from "../../web/src/generated/protocol";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { harnessTest } from "../lib/harness";

const mockModels: Readonly<Record<string, string>> = {
  claude: "claude-opus-5-5",
  codex: "gpt-5.6-sol",
  agy: "gemini-4-neon",
};

const step = 300;

function usageUrl(baseURL: string, account: string, from: number, to: number) {
  const url = new URL(serverEndpoints.usageHistory, baseURL);
  url.search = new URLSearchParams({
    account,
    from: String(from),
    to: String(to),
  }).toString();
  return url;
}

async function fetchUsage(url: URL): Promise<UsageHistoryResponse> {
  const response = await fetch(url);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.match(
    response.headers.get("content-type") ?? "",
    /^application\/json\b/
  );
  return response.json();
}

// Only these record tokens.
harnessTest(
  "record live model token usage",
  {
    only: ["claude", "codex", "agy"],
    because: "Only these record tokens",
  },
  async ({ agentType, backend, client }) => {
    const from = Math.floor(Date.now() / 1000 / step) * step;
    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    await client.waitFor("first turn result", () =>
      client.tasks
        .get(tid)
        ?.messages.some((message) => message.type === "result")
    );
    const to = (Math.floor(Date.now() / 1000 / step) + 2) * step;
    const url = usageUrl(backend.baseURL, agentType, from, to);
    const history = await client.waitFor(
      "positive output token usage for the live model",
      async () => {
        const usage = await fetchUsage(url);
        return (
          usage.tokens.some(
            ({ model, kind, values }) =>
              model === mockModels[agentType] &&
              kind === "output" &&
              values.some((value) => value > 0)
          ) && usage
        );
      }
    );

    assert.deepEqual(
      {
        account: history.account,
        from: history.from,
        to: history.to,
        step: history.step,
      },
      { account: agentType, from, to, step }
    );
    assert.ok(Array.isArray(history.accounts));
    assert.ok(history.accounts.every((account) => typeof account === "string"));
    assert.ok(history.accounts.includes(agentType));
    assert.ok(Array.isArray(history.rows));
    assert.ok(Array.isArray(history.tokens));
    for (const { model, kind, values } of history.tokens) {
      assert.equal(typeof model, "string");
      assert.ok(
        ["input", "cacheRead", "cacheWrite", "output", "reasoning"].includes(
          kind
        )
      );
      assert.ok(Array.isArray(values));
      assert.equal(values.length, (to - from) / step);
      assert.ok(values.every((value) => Number.isInteger(value) && value >= 0));
    }
  }
);
