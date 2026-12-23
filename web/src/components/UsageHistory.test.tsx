/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import type {
  AgentUsageMessage,
  UsageHistoryResponse,
} from "../generated/protocol";
import { OverlayProvider } from "../overlay";
import { serverEndpoints } from "../serverEndpoints";
import { actStep, ownedRoots } from "../test-support/preactAct";
import type { UsageChart } from "./UsageChart";
import { UsageHistory } from "./UsageHistory";

vi.mock("./UsageChart", () => ({
  UsageChart: ({ title, series }: Parameters<typeof UsageChart>[0]) => (
    <section aria-label={title}>
      {series.map(({ label, slot }) => (
        <span key={label} data-slot={slot}>
          {label}
        </span>
      ))}
    </section>
  ),
}));

// Fetches on its own; UsageCapacityChart.test.tsx covers it.
vi.mock("./UsageCapacityChart", () => ({ UsageCapacityChart: () => null }));

const roots = ownedRoots();
const account = "shared-account";

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function usage(
  agent: string,
  label = account,
  updatedAt = 1,
): AgentUsageMessage {
  return {
    type: "agent_usage",
    agent,
    provider_account_label: label,
    updated_at: updatedAt,
    rows: [],
  };
}

function mountHistory(initial: Record<string, AgentUsageMessage> = {}) {
  const root = roots.create();
  const requests: {
    url: URL;
    signal: AbortSignal;
    resolve: (response: Response) => void;
  }[] = [];
  vi.stubGlobal("fetch", (url: string, { signal }: { signal: AbortSignal }) => {
    return new Promise<Response>((resolve) => {
      requests.push({ url: new URL(url, location.href), signal, resolve });
    });
  });
  const rerender = (live: Record<string, AgentUsageMessage>) => {
    roots.render(
      <OverlayProvider>
        <UsageHistory initialAccount={account} live={live} onClose={() => {}} />
      </OverlayProvider>,
      root,
    );
  };
  rerender(initial);

  // The transport can deliver a response after abort, exercising the stale
  // result guard independently of fetch's usual cancellation.
  const reply = (index: number, labels: string[]) =>
    actStep(() => {
      const { url, resolve } = requests[index]!;
      const to = Number(url.searchParams.get("to"));
      const from = Number(url.searchParams.get("from"));
      const response: UsageHistoryResponse = {
        account,
        accounts: [account],
        from,
        to,
        step: 300,
        rows: labels.map((label) => ({
          id: label,
          label,
          runs: [
            {
              first: to - 300,
              last: to - 300,
              utilization: 40,
              connectedToPrevious: false,
            },
          ],
          pace: [],
        })),
        tokens: [],
      };
      resolve(new Response(JSON.stringify(response)));
    });
  const fail = (index: number) =>
    actStep(() => {
      requests[index]!.resolve(new Response(null, { status: 503 }));
    });

  return {
    requests,
    rerender,
    reply,
    fail,
    chart: () => root.querySelector('[aria-label="Plan utilization"]'),
    error: () => root.querySelector('[role="alert"]')?.textContent,
    pickRange: (days: number) =>
      act(() => {
        Array.from(root.querySelectorAll("button"))
          .find((button) => button.textContent === `${days} d`)!
          .click();
      }),
  };
}

it("fetches the initial seven-day range once, even with live usage already present", async () => {
  vi.spyOn(Date, "now").mockReturnValue(1_800_000_000_250);
  const history = mountHistory({ codex: usage("codex") });

  expect(history.requests).toHaveLength(1);
  const { url } = history.requests[0]!;
  expect(url.pathname).toBe(serverEndpoints.usageHistory);
  expect(Object.fromEntries(url.searchParams)).toEqual({
    account,
    from: String(1_800_000_001 - 7 * 86_400),
    to: "1800000001",
  });
  await history.reply(0, ["Initial"]);
  expect(history.chart()?.textContent).toBe("Initial");
  expect(history.requests).toHaveLength(1);
});

it("replaces a pending request on a matching usage update and ignores its late response", async () => {
  const history = mountHistory();
  history.rerender({ codex: usage("codex") });

  expect(history.requests).toHaveLength(2);
  expect(history.requests[0]!.signal.aborted).toBe(true);
  expect(history.requests[1]!.signal.aborted).toBe(false);
  await history.reply(1, ["Current"]);
  await history.reply(0, ["Stale"]);
  expect(history.chart()?.textContent).toBe("Current");
  expect(history.error()).toBeUndefined();
});

it("keeps the existing request on unrelated updates and rerenders", () => {
  const codex = usage("codex");
  const history = mountHistory({ codex });
  history.rerender({ codex, claude: usage("claude", "other-account") });
  history.rerender({ codex, claude: usage("claude", "other-account", 2) });

  expect(history.requests).toHaveLength(1);
  expect(history.requests[0]!.signal.aborted).toBe(false);
});

it("recomputes the range end when matching live usage changes", () => {
  const clock = vi.spyOn(Date, "now").mockReturnValue(1_800_000_000_250);
  const history = mountHistory({ codex: usage("codex") });
  clock.mockReturnValue(1_800_000_300_750);
  history.rerender({ codex: usage("codex", account, 2) });

  expect(Object.fromEntries(history.requests[1]!.url.searchParams)).toEqual({
    account,
    from: String(1_800_000_301 - 7 * 86_400),
    to: "1800000301",
  });
});

it("shows an error without the previous chart when a new range fails", async () => {
  const history = mountHistory();
  await history.reply(0, ["Seven-day chart"]);
  expect(history.chart()?.textContent).toBe("Seven-day chart");

  await history.pickRange(30);
  expect(history.chart()).toBeNull();
  await history.fail(1);

  expect(history.error()).toBe("Could not load usage history.");
  expect(history.chart()).toBeNull();
});

it("preserves the chart on refresh failure and clears the error after a successful refresh", async () => {
  const history = mountHistory();
  await history.reply(0, ["Last loaded"]);
  history.rerender({ codex: usage("codex") });
  expect(history.chart()?.textContent).toBe("Last loaded");
  await history.fail(1);
  expect(history.error()).toBe("Could not load usage history.");
  expect(history.chart()?.textContent).toBe("Last loaded");

  history.rerender({ codex: usage("codex", account, 2) });
  await history.reply(2, ["Refreshed"]);

  expect(history.error()).toBeUndefined();
  expect(history.chart()?.textContent).toBe("Refreshed");
});

it("keeps plan chart slots beyond eight when changing ranges", async () => {
  const history = mountHistory();
  const plans = Array.from({ length: 10 }, (_, i) => `Plan ${i + 1}`);
  const plotted = () =>
    Array.from(history.chart()!.querySelectorAll("[data-slot]"), (item) => [
      item.textContent,
      Number(item.getAttribute("data-slot")),
    ]);
  await history.reply(0, plans);
  expect(plotted()).toEqual(plans.map((label, i) => [label, i + 1]));

  await history.pickRange(30);
  await history.reply(1, ["Plan 10", "New plan", "Plan 9"]);
  expect(Object.fromEntries(plotted())).toEqual({
    "Plan 10": 10,
    "New plan": 1,
    "Plan 9": 9,
  });
});

it("refetches once when two agents on the displayed account update in one batch", async () => {
  const history = mountHistory({
    first: usage("first"),
    second: usage("second"),
  });
  await history.reply(0, ["Initial"]);

  history.rerender({
    first: usage("first", account, 2),
    second: usage("second", account, 2),
  });

  expect(history.requests).toHaveLength(2);
  await history.reply(1, ["After batch"]);
  expect(history.chart()?.textContent).toBe("After batch");
});
