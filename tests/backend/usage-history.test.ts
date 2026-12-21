import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import type { UsageHistoryResponse } from "../../web/src/generated/protocol";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { harnessTest } from "../lib/harness";

const step = 300;
const day = 24 * 60 * 60;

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

harnessTest(
  "reject invalid usage history queries",
  {},
  async ({ agentType, backend }) => {
    const now = Math.floor(Date.now() / 1000);
    const from = now - step;
    const validUrl = () => usageUrl(backend.baseURL, agentType, from, now);
    const invalidQueries: Record<string, (params: URLSearchParams) => void> = {
      "legacy agent parameter": (params) => {
        params.set("agent", params.get("account")!);
        params.delete("account");
      },
      "non-numeric from": (params) => params.set("from", "yesterday"),
      "non-numeric to": (params) => params.set("to", "today"),
      "equal endpoints": (params) => params.set("to", String(from)),
      "reversed endpoints": (params) => params.set("to", String(from - 1)),
      "range over 400 days": (params) =>
        params.set("from", String(now - 400 * day - 1)),
      "end over one day ahead": (params) =>
        params.set("to", String(now + 2 * day)),
    };

    for (const key of ["account", "from", "to"]) {
      invalidQueries[`missing ${key}`] = (params) => params.delete(key);
      invalidQueries[`duplicate ${key}`] = (params) =>
        params.append(key, params.get(key)!);
    }
    for (const [label, change] of Object.entries(invalidQueries)) {
      const url = validUrl();
      change(url.searchParams);
      const response = await fetch(url);
      await response.body?.cancel();
      assert.equal(response.status, 400, label);
    }
  }
);

harnessTest(
  "list accounts with imported usage history",
  {},
  async ({ backend, client }) => {
    const importedAccount = "archived-account";
    const from = Math.floor(Date.now() / 1000 / step) * step - step;
    const to = from + step;

    client.disconnect();
    await backend.stop();
    // Seed the usage rows that an offline import leaves in the migrated DB.
    execFileSync("sqlite3", [
      join(backend.workDir, "data/cydo/cydo.db"),
      `INSERT INTO token_usage_buckets
         (account, model, bucket, origin, input, cache_read, cache_write, output, reasoning)
       VALUES ('${importedAccount}', 'archived-model', ${from}, 1, 0, 0, 0, 17, 0);
       INSERT INTO plan_usage_rows (account, row_id, label, models, measure_kind, period_s)
       VALUES ('${importedAccount}', 'five_hour', '5h', '["archived-model"]', 'percent', 18000);
       INSERT INTO plan_usage_runs
         (account, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s)
       VALUES
         ('${importedAccount}', 'five_hour', 1, ${from - 3600}, ${from - 3600}, 30, ${from + 3600}, 18000),
         ('${importedAccount}', 'five_hour', 1, ${to}, ${to}, 40, ${from + 3600}, 18000)`,
    ]);
    await backend.start();
    await client.reconnect();

    const unknownAccount = "unknown-account";
    const empty = await fetchUsage(
      usageUrl(backend.baseURL, unknownAccount, from, to)
    );
    const expected: UsageHistoryResponse = {
      accounts: [importedAccount],
      account: unknownAccount,
      from,
      to,
      step,
      rows: [],
      tokens: [],
    };
    assert.deepEqual(empty, expected);

    const imported = await fetchUsage(
      usageUrl(backend.baseURL, importedAccount, from, to)
    );
    assert.deepEqual(imported.rows, [
      {
        id: "five_hour",
        label: "5h",
        models: ["archived-model"],
        periodSeconds: 18000,
        runs: [],
        pace: [],
      },
    ]);
    const beforeSuccessor = await fetchUsage(
      usageUrl(backend.baseURL, importedAccount, from - 3600, to)
    );
    const [row] = beforeSuccessor.rows;
    assert.ok(row);
    assert.equal(row.runs.length, 1);
    const [first] = row.pace;
    assert.ok(first);
    assert.equal(first.t, from - 3600);
    assert.equal(typeof first.value, "number");
    assert.ok(row.pace.every(({ t }) => t >= from - 3600 && t < to));
    assert.equal(row.pace.at(-1)?.t, to - step);
    assert.equal(row.pace.at(-1)?.value ?? null, null);

    assert.deepEqual(
      imported.tokens.find(
        ({ model, kind }) => model === "archived-model" && kind === "output"
      )?.values,
      [17]
    );
  }
);

harnessTest(
  "merge live usage history for two agents sharing an account",
  {
    cydoConfig: (driver) => `default_agent: interactive
workspaces:
  local: {root: /tmp/cydo-test-workspace}
agents:
  interactive: {driver: ${driver}, provider_account_label: shared-account}
  automatic: {driver: ${driver}, provider_account_label: shared-account}
`,
  },
  async ({ backend, client }) => {
    const from = Math.floor(Date.now() / 1000 / step) * step;
    const url = usageUrl(backend.baseURL, "shared-account", from, from + day);
    const output = ({ tokens }: UsageHistoryResponse) =>
      tokens
        .filter(({ kind }) => kind === "output")
        .flatMap(({ values }) => values)
        .reduce((sum, value) => sum + value, 0);

    const interactive = await client.createTask("interactive", "hello");
    await client.waitForTurnIdle(interactive);
    const first = await client.waitFor("interactive usage in shared account", async () => {
      const history = await fetchUsage(url);
      return output(history) > 0 ? history : undefined;
    });
    assert.deepEqual(first.accounts, ["shared-account"]);

    const automatic = await client.createTask("automatic", "hello");
    await client.waitForTurnIdle(automatic);
    const merged = await client.waitFor("automatic usage added to shared account", async () => {
      const history = await fetchUsage(url);
      return output(history) > output(first) ? history : undefined;
    });
    assert.equal(merged.account, "shared-account");
    assert.deepEqual(merged.accounts, ["shared-account"]);
  }
);
