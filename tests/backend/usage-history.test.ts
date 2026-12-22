import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import type {
  UsageCapacityResponse,
  UsageHistoryResponse,
} from "../../web/src/generated/protocol";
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

function capacityUrl(
  baseURL: string,
  account: string,
  row: string,
  utcOffsets = "0:0"
) {
  const url = new URL(serverEndpoints.usageCapacity, baseURL);
  url.search = new URLSearchParams({ account, row, utcOffsets }).toString();
  return url;
}

async function statusOf(url: URL): Promise<number> {
  const response = await fetch(url);
  await response.body?.cancel();
  return response.status;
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

harnessTest(
  "expose daily plan capacity evidence",
  {},
  async ({ backend, client }) => {
    const start = (Math.floor(Date.now() / 1000 / day) - 2) * day;
    const at = (seconds: number) => start + seconds;

    client.disconnect();
    await backend.stop();
    execFileSync("sqlite3", [
      join(backend.workDir, "data/cydo/cydo.db"),
      `INSERT INTO plan_usage_rows (account, row_id, label, models, measure_kind, period_s)
       VALUES
         ('first', 'five_hour', '5h', NULL, 'percent', 18000),
         ('second', 'seven_day', 'Week', NULL, 'percent', 604800),
         ('third', 'codex:primary', 'Week', NULL, 'percent', 604800);
       INSERT INTO plan_usage_runs
         (account, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s)
       VALUES
         ('first', 'five_hour', 1, ${at(10000)}, ${at(10100)}, 10, ${at(18000)}, 18000),
         ('first', 'five_hour', 1, ${at(10900)}, ${at(11000)}, 14, ${at(18000)}, 18000),
         ('second', 'seven_day', 1, ${at(3600)}, ${at(3600)}, 30, ${at(600000)}, 604800),
         ('second', 'seven_day', 1, ${at(4000)}, ${at(4000)}, 31, ${at(600000)}, 604800),
         ('third', 'codex:primary', 1, ${at(3600)}, ${at(4000)}, 30, ${at(600000)}, 604800);
       INSERT INTO token_usage_buckets
         (account, model, bucket, origin, input, cache_read, cache_write, output, reasoning)
       VALUES
         ('first', 'claude-opus-5-5', ${at(9600)}, 0, 100, 2, 3, 4, 1),
         ('first', 'claude-opus-5-6', ${at(9600)}, 0, 1, 0, 0, 0, 0),
         ('first', 'claude-opus-5-5', ${at(10200)}, 0, 200, 0, 0, 0, 0),
         ('second', 'claude-sonnet-5-6', ${at(3000)}, 1, 50, 0, 0, 0, 0)`,
    ]);
    await backend.start();
    await client.reconnect();

    const before = Math.floor(Date.now() / 1000);
    const response = await fetch(
      capacityUrl(backend.baseURL, "first", "five_hour")
    );
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("cache-control"), "no-store");
    const { to, next, ...evidence }: UsageCapacityResponse =
      await response.json();
    const after = Math.floor(Date.now() / 1000);
    assert.equal(to % 10800, 0);
    assert.ok(to <= after && next > before);
    assert.equal(next, to + 10800);

    const tokens = (
      model: string,
      input: number,
      cacheRead = 0,
      cacheWrite = 0,
      output = 0
    ) => ({ model, input, cacheRead, cacheWrite, output });
    const oneDay = { start, end: start + day, pieces: 1, suspect: false };
    const expected: Omit<UsageCapacityResponse, "to" | "next"> = {
      row: {
        account: "first",
        id: "five_hour",
        label: "5h",
        days: [
          {
            ...oneDay,
            origin: "mixed",
            blocks: [
              { rise: 0, tokens: [tokens("opus", 101, 2, 3, 4)] },
              { rise: 4, tokens: [tokens("opus", 200)] },
            ],
          },
        ],
      },
      siblings: [
        {
          account: "second",
          id: "seven_day",
          label: "Week",
          days: [
            {
              ...oneDay,
              origin: "imported",
              blocks: [{ rise: 1, tokens: [tokens("sonnet", 50)] }],
            },
          ],
        },
      ],
    };
    assert.deepEqual(evidence, expected);

    for (const [account, row] of [
      ["first", "seven_day"],
      ["first", "unknown"],
      ["unknown", "five_hour"],
    ] as const)
      assert.equal(
        await statusOf(capacityUrl(backend.baseURL, account, row)),
        404,
        `${account}/${row}`
      );

    const validUrl = () => capacityUrl(backend.baseURL, "first", "five_hour");
    for (const key of ["account", "row", "utcOffsets"]) {
      const missing = validUrl();
      missing.searchParams.delete(key);
      assert.equal(await statusOf(missing), 400, `missing ${key}`);
      const duplicate = validUrl();
      duplicate.searchParams.append(key, duplicate.searchParams.get(key)!);
      assert.equal(await statusOf(duplicate), 400, `duplicate ${key}`);
    }
    for (const utcOffsets of [
      "",
      "0",
      "now:0",
      "0:east",
      "0:86400",
      "0:0,0:3600",
      "0:0,",
    ])
      assert.equal(
        await statusOf(
          capacityUrl(backend.baseURL, "first", "five_hour", utcOffsets)
        ),
        400,
        utcOffsets
      );
  }
);

harnessTest(
  "refuse usage capacity requests without a session",
  {},
  async ({ backend, client }) => {
    const url = capacityUrl(backend.baseURL, "first", "five_hour");
    client.disconnect();
    await backend.stop();
    delete backend.env.CYDO_AUTH;
    execFileSync(backend.executable, ["passwd"], {
      cwd: backend.cwd,
      env: backend.env,
      input: "capacity-password\n",
    });
    await backend.start();
    assert.equal(await statusOf(url), 401);

    // The harness client has no session to sign in with.
    await backend.stop();
    backend.env.CYDO_AUTH = "disabled";
    await backend.start();
    await client.reconnect();
    assert.equal(await statusOf(url), 404);
  }
);
