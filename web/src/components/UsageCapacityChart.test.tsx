/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type {
  AgentUsageMessage,
  UsageCapacityResponse,
  UsageCapacityRow,
  UsageHistoryRow,
} from "../generated/protocol";
import { serverEndpoints } from "../serverEndpoints";
import { actPoll, actStep, ownedRoots } from "../test-support/preactAct";
import {
  DAY,
  FIRST,
  response,
  syntheticRow,
  type Design,
} from "../test-support/usageCapacityRows";
import vectors from "../testing/usage-capacity-vectors.json";
import { fitCapacity } from "../usageCapacity/capacityFit";
import { ThemeContext, type Theme } from "../useTheme";
import { UsageCapacityChart } from "./UsageCapacityChart";

type PlotOptions = {
  scales: { y: { range: [number, number] } };
  hooks: {
    ready: ((self: unknown) => void)[];
    setCursor: ((self: unknown) => void)[];
  };
};

const plots = vi.hoisted(
  () =>
    [] as {
      options: PlotOptions;
      alive: boolean;
      setCursor: (at: { left: number; top: number }) => void;
    }[],
);
vi.mock("uplot", () => ({
  default: class {
    static pxRatio = 1;
    alive = true;
    // jsdom measures every element as 0 wide.
    width = 0;
    bbox = { left: 0 };
    cursor = {};
    constructor(
      readonly options: PlotOptions,
      readonly data: number[][],
    ) {
      plots.push(this);
      // As uPlot does, report no cursor and then that it is ready.
      queueMicrotask(() => {
        if (!this.alive) return;
        this.setCursor({ left: -10, top: -10 });
        options.hooks.ready[0]!(this);
      });
    }
    // Pixels are day indexes here.
    valToPos(time: number) {
      return this.data[0]!.indexOf(time);
    }
    setSize() {}
    setCursor({ left, top }: { left: number; top: number }) {
      this.cursor = { idx: left < 0 ? null : left, left, top };
      this.options.hooks.setCursor[0]!(this);
    }
    destroy() {
      this.alive = false;
    }
  },
}));

/** A worker the test answers, with the real fit of what it was sent. */
class FakeWorker extends EventTarget {
  request?: UsageCapacityResponse;
  terminated = false;
  constructor() {
    super();
    workers.push(this);
  }
  postMessage(request: UsageCapacityResponse) {
    this.request = request;
  }
  terminate() {
    this.terminated = true;
  }
  reply(type: "level" | "bands") {
    const fit = fitCapacity(this.request!);
    const result = type === "level" ? fit.result : fit.bands();
    return actStep(() => {
      this.dispatchEvent(
        new MessageEvent("message", { data: { type, result } }),
      );
    });
  }
  fail() {
    return actStep(() => {
      this.dispatchEvent(new Event("error"));
    });
  }
}

const workers: FakeWorker[] = [];
const roots = ownedRoots();
const account = "shared-account";
const HOUR = 3600;

beforeEach(() => {
  workers.length = 0;
  plots.length = 0;
  vi.stubGlobal("Worker", FakeWorker);
  vi.stubGlobal(
    "ResizeObserver",
    class {
      constructor(private readonly report: () => void) {}
      // A browser reports the size at once.
      observe() {
        queueMicrotask(this.report);
      }
      disconnect() {}
    },
  );
  vi.spyOn(console, "error").mockImplementation(() => {});
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

/** Allowance doubles on day 24. */
const changed: Design = {
  seed: 5,
  days: 30,
  changes: [{ at: 24, allowance: 2 }],
};

const limits: UsageHistoryRow[] = [
  {
    id: "model_scoped:Fable",
    label: "1h Fable",
    models: ["fable"],
    runs: [],
    pace: [],
  },
  { id: "five_hour", label: "5h", runs: [], pace: [] },
  { id: "seven_day", label: "Week", runs: [], pace: [] },
];

function usage(updatedAt: number): AgentUsageMessage {
  return {
    type: "agent_usage",
    agent: "claude",
    provider_account_label: account,
    updated_at: updatedAt,
    rows: [],
  };
}

function mount() {
  const root = roots.create();
  const requests: {
    url: URL;
    resolve: (response: Response) => void;
  }[] = [];
  vi.stubGlobal("fetch", (url: string) => {
    return new Promise<Response>((resolve) => {
      requests.push({ url: new URL(url, location.href), resolve });
    });
  });
  const render = (
    live: Record<string, AgentUsageMessage> = {},
    theme: Theme = "dark",
  ) => {
    roots.render(
      <ThemeContext.Provider value={theme}>
        <UsageCapacityChart account={account} rows={limits} live={live} />
      </ThemeContext.Provider>,
      root,
    );
  };
  render();

  const reply = async (
    row: UsageCapacityRow,
    extra: Partial<UsageCapacityResponse> = {},
  ) => {
    await actStep(() => {
      requests
        .at(-1)!
        .resolve(new Response(JSON.stringify({ ...response(row), ...extra })));
    });
  };
  const select = (label: string) =>
    [...root.querySelectorAll("label")]
      .find((element) => element.textContent.startsWith(label))!
      .querySelector("select")!;
  const choose = (label: string, value: string) =>
    actStep(() => {
      const element = select(label);
      element.value = value;
      element.dispatchEvent(new Event("change", { bubbles: true }));
    });
  const legend = () =>
    [...root.querySelectorAll(".usage-chart-legend li")].map((item) =>
      item.textContent.trim(),
    );
  const plot = async () => {
    await actPoll({
      description: "plot",
      ready: () => plots.some((p) => p.alive),
    });
    return plots.filter((p) => p.alive).at(-1)!;
  };
  /** Moves the cursor over the day of an index, or off the plot. */
  const hover = async (index: number | null) => {
    const current = await plot();
    await actStep(() => {
      current.setCursor(
        index === null ? { left: -10, top: -10 } : { left: index, top: 5 },
      );
    });
  };
  const tooltip = () =>
    [...root.querySelectorAll(".usage-chart-tooltip div")].map(
      (line) => line.textContent,
    );
  const table = (name: string) =>
    [...root.querySelectorAll(`table[aria-label="${name}"] tr`)].map((row) =>
      [...row.children].map((cell) => cell.textContent),
    );
  const costs = () =>
    root.querySelector("caption")?.textContent ?? "no cost table";
  return {
    root,
    requests,
    render,
    reply,
    select,
    choose,
    legend,
    plot,
    hover,
    tooltip,
    table,
    costs,
    text: () => root.textContent,
    alert: () => root.querySelector('[role="alert"]')?.textContent,
  };
}

it("asks for the first limit that is not model-specific", () => {
  const chart = mount();

  expect(chart.select("Plan limit").value).toBe("five_hour");
  const { url } = chart.requests[0]!;
  expect(url.pathname).toBe(serverEndpoints.usageCapacity);
  expect(url.searchParams.get("account")).toBe(account);
  expect(url.searchParams.get("row")).toBe("five_hour");
  expect(url.searchParams.get("utcOffsets")).toMatch(/^\d+:-?\d+/);
  expect(chart.root.querySelector('[role="status"]')?.textContent).toBe(
    "Calculating…",
  );
});

it("shows the level first, then its bands on the same scale", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  expect(chart.text()).toContain("Calculating…");

  await workers[0]!.reply("level");
  const before = (await chart.plot()).options.scales.y.range;
  expect(chart.legend()).toEqual([
    "Level",
    "Day, with its 80% range",
    "Change",
  ]);

  await workers[0]!.reply("bands");
  expect(chart.legend()).toContain("80% range of the level");
  expect((await chart.plot()).options.scales.y.range).toEqual(before);
  expect(chart.text()).not.toContain("Calculating…");
});

it("describes a day in the tooltip and in the table", async () => {
  const chart = mount();
  const row = syntheticRow(changed);
  row.days[2]!.suspect = true;
  row.days[1]!.origin = "imported";
  await chart.reply(row);
  await workers[0]!.reply("bands");
  const { result } = fitCapacity(response(row));
  if (result.outcome !== "fit") throw new Error("Expected a level");

  await chart.hover(24);
  const changeDay = chart.tooltip();
  expect(changeDay).toEqual(
    expect.arrayContaining([
      expect.stringMatching(/^80% range [\d.]+–[\d.]+$/),
      expect.stringMatching(/^[\d,.]+ MTok, \d+ points?$/),
      expect.stringMatching(/^Level [\d.]+ \([\d.]+–[\d.]+\)$/),
      expect.stringMatching(
        /^Allowance ×[\d.]+ \(80% range ×[\d.]+ to ×[\d.]+\)\. Confidence that something changed: over 99\.9%$/,
      ),
      "Live",
      "By model: Opus 100%",
      expect.stringMatching(
        /^By kind: Input [\d.]+%, Cache read \d+%, Cache write [\d.]+%, Output [\d.]+%$/,
      ),
    ]),
  );
  await chart.hover(1);
  expect(chart.tooltip()).toContain("Imported");
  await chart.hover(2);
  expect(chart.tooltip()).toContain(
    "Left out of the fit: the plan rose with almost no recorded tokens",
  );
  expect(chart.legend()).toContain("Left out of the fit");

  const rows = chart.table("Work per 1% of plan used");
  expect(rows).toHaveLength(31);
  expect(rows[3]!.at(-1)).toBe(
    "Left out of the fit: the plan rose with almost no recorded tokens",
  );
  expect(rows[25]!.at(-1)).toMatch(/^Allowance ×/);
});

it("switches between the average mix and raw tokens", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");
  const value = () => chart.table("Work per 1% of plan used")[1]![1];
  const average = value();
  expect(chart.text()).toContain("MTok per 1% at your average mix");

  await chart.choose("Unit", "raw");
  expect(chart.text()).toContain("Raw MTok per 1%");
  expect(value()).not.toBe(average);
  expect(workers).toHaveLength(1);
});

it("follows the hovered segment with the cost table, else the current one", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");

  const current = chart.costs();
  expect(current).toContain("current period from");
  await chart.hover(3);
  expect(chart.costs()).not.toContain("current");
  await chart.hover(null);
  expect(chart.costs()).toBe(current);
  expect(chart.table("Cost by model and token kind")[1]![0]).toBe("Opus");
});

it("leaves a cost blank with a reason that screen readers get", async () => {
  const chart = mount();
  await chart.reply(
    syntheticRow({
      seed: 7,
      days: 30,
      volume: { input: 0, cacheRead: 300, cacheWrite: 10, output: 2 },
    }),
  );
  await workers[0]!.reply("bands");

  const input = chart.root.querySelector(
    'table[aria-label="Cost by model and token kind"] tbody td',
  )!;
  const reason = "No tokens of this kind on the days used for the fit";
  expect(input.getAttribute("title")).toBe(reason);
  const spoken = input.querySelector(".usage-capacity-hidden")!;
  expect(spoken.textContent).toBe(reason);
  expect(input.textContent).toBe(reason);
});

it("shows raw daily values when there is too little for a level", async () => {
  const chart = mount();
  await chart.reply(syntheticRow({ seed: 1, days: 3 }));
  await workers[0]!.reply("bands");

  expect(chart.text()).toContain("Not enough data for a level yet");
  expect(chart.text()).toContain("Raw MTok per 1%");
  expect(chart.select("Unit").disabled).toBe(true);
  expect(chart.legend()).toEqual(["Day, with its 80% range"]);
  const rows = chart.table("Work per 1% of plan used");
  expect(rows).toHaveLength(4);
  expect(rows[1]![1]).toMatch(/^[\d.,]+$/);
});

it("shows an error and the raw daily values when the worker fails", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("level");
  await workers[0]!.fail();

  expect(chart.alert()).toBe("Could not compute the level.");
  expect(chart.legend()).toEqual(["Day"]);
  expect(chart.table("Work per 1% of plan used")).toHaveLength(31);
  expect(chart.text()).toContain("Raw MTok per 1%");
});

it("says when the evidence cannot be loaded", async () => {
  const chart = mount();
  await actStep(() => {
    chart.requests[0]!.resolve(new Response(null, { status: 503 }));
  });

  expect(chart.alert()).toBe("Could not load work per 1% of plan data.");
  expect(chart.text()).not.toContain("Calculating…");
});

it("terminates the old worker on another limit and ignores its result", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await chart.choose("Plan limit", "seven_day");

  expect(workers[0]!.terminated).toBe(true);
  await workers[0]!.reply("bands");
  expect(chart.text()).toContain("Calculating…");
  expect(chart.legend()).toEqual([]);
});

it("terminates the worker when it is removed", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await act(() => {
    roots.render(<div />, chart.root);
  });

  expect(workers[0]!.terminated).toBe(true);
});

it("asks again only after the next block, and refits only new evidence", async () => {
  const now = vi.spyOn(Date, "now");
  const row = syntheticRow(changed);
  const next = FIRST + 30 * DAY;
  now.mockReturnValue((next - HOUR) * 1000);
  const chart = mount();
  await chart.reply(row, { next });
  await workers[0]!.reply("bands");

  chart.render({ claude: usage(1) });
  await actStep();
  expect(chart.requests).toHaveLength(1);

  now.mockReturnValue(next * 1000);
  await actStep(() => {
    chart.render({ claude: usage(2) });
  });
  expect(chart.requests).toHaveLength(2);
  await chart.reply(row, { to: next, next: next + 3 * HOUR });
  expect(workers).toHaveLength(1);

  now.mockReturnValue((next + 3 * HOUR) * 1000);
  await actStep(() => {
    chart.render({ claude: usage(3) });
  });
  await chart.reply(syntheticRow({ ...changed, days: 31 }), {
    next: next + 6 * HOUR,
  });
  expect(workers).toHaveLength(2);
  // The previous fit stays until the new level arrives.
  expect(chart.table("Work per 1% of plan used")).toHaveLength(31);
  expect(chart.legend()).toContain("80% range of the level");
  await workers[1]!.reply("level");
  expect(chart.table("Work per 1% of plan used")).toHaveLength(32);
  expect(chart.legend()).not.toContain("80% range of the level");
  const scale = (await chart.plot()).options.scales.y.range;
  await workers[1]!.reply("bands");
  expect(chart.legend()).toContain("80% range of the level");
  expect((await chart.plot()).options.scales.y.range).toEqual(scale);
});

it("shows a fitted limit again at once and without a new fit", async () => {
  const chart = mount();
  const first = syntheticRow(changed);
  await chart.reply(first);
  await workers[0]!.reply("bands");
  await chart.choose("Plan limit", "seven_day");
  await chart.reply(syntheticRow({ seed: 2, days: 3, id: "seven_day" }));
  await workers[1]!.reply("bands");

  await chart.choose("Plan limit", "five_hour");
  expect(chart.table("Work per 1% of plan used")).toHaveLength(31);
  await chart.reply(first);
  expect(workers).toHaveLength(2);
  expect(chart.table("Work per 1% of plan used")).toHaveLength(31);
});

/** Renders just before the next block and returns a clock to move past it. */
function beforeNext() {
  const now = vi.spyOn(Date, "now");
  const next = FIRST + 30 * DAY;
  now.mockReturnValue((next - 1) * 1000);
  return {
    next,
    at: (time: number) => now.mockReturnValue(time * 1000),
  };
}

const otherAccount = (updatedAt: number): AgentUsageMessage => ({
  ...usage(updatedAt),
  agent: "codex",
  provider_account_label: "another-account",
});

it("asks on another account's message, but not before the next block", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  await chart.reply(syntheticRow(changed), { next });

  await actStep(() => {
    chart.render({ codex: otherAccount(1) });
  });
  expect(chart.requests).toHaveLength(1);
  at(next);
  await actStep(() => {
    chart.render({ codex: otherAccount(2) });
  });
  expect(chart.requests).toHaveLength(2);
});

it.each([
  ["before", -1, 1],
  ["at", 0, 2],
])(
  "counts a message of a pending request by its arrival, %s the next block",
  async (_, offset, requests) => {
    const { next, at } = beforeNext();
    const chart = mount();

    at(next + offset);
    await actStep(() => {
      chart.render({ claude: usage(1) });
    });
    expect(chart.requests).toHaveLength(1);
    at(next + 2);
    await chart.reply(syntheticRow(changed), { next });
    expect(chart.requests).toHaveLength(requests);
    await chart.reply(syntheticRow(changed), { next: next + 3 * HOUR });
    expect(chart.requests).toHaveLength(requests);
  },
);

it("does not ask again without a message, or before the next block", async () => {
  const { next, at } = beforeNext();
  const chart = mount();

  await actStep(() => {
    chart.render({ claude: usage(1) });
  });
  await chart.reply(syntheticRow(changed), { next });
  expect(chart.requests).toHaveLength(1);
  at(next - 1);
  await actStep(() => {
    chart.render({ claude: usage(3) });
  });

  at(next);
  await actStep(() => {
    chart.render({ claude: usage(2) });
  });
  // The response's next has passed, with nothing received since. It is even
  // behind the earlier messages, as for a browser whose clock is ahead.
  await chart.reply(syntheticRow(changed), { next: next - 2 });
  expect(chart.requests).toHaveLength(2);
});

it("waits after a failed request before a live message retries it", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  const fail = () =>
    actStep(() => {
      chart.requests.at(-1)!.resolve(new Response(null, { status: 503 }));
    });
  await fail();

  for (const [i, delay] of [0, 1, 59].entries()) {
    at(next - 1 + delay);
    await actStep(() => {
      chart.render({ claude: usage(i + 1) });
    });
  }
  expect(chart.requests).toHaveLength(1);
  at(next - 1 + 60);
  await actStep(() => {
    chart.render({ claude: usage(4) });
  });
  await actStep(() => {
    chart.render({ claude: usage(5) });
  });
  expect(chart.requests).toHaveLength(2);

  await fail();
  await chart.choose("Plan limit", "seven_day");
  expect(chart.requests).toHaveLength(3);
});

it("refits when only the siblings' evidence changes", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  const row = syntheticRow(changed);
  const sibling = (days: number) =>
    syntheticRow({ seed: 33, days, id: "seven_day" });
  await chart.reply(row, { next, siblings: [sibling(30)] });
  await workers[0]!.reply("bands");

  at(next);
  await actStep(() => {
    chart.render({ claude: usage(1) });
  });
  await chart.reply(row, { next: next + 3 * HOUR, siblings: [sibling(31)] });
  expect(workers).toHaveLength(2);
});

it("discards a late response of the previous limit", async () => {
  const chart = mount();
  await chart.choose("Plan limit", "seven_day");
  await chart.reply(syntheticRow({ seed: 2, days: 3, id: "seven_day" }));
  await actStep(() => {
    chart.requests[0]!.resolve(
      new Response(JSON.stringify(response(syntheticRow(changed)))),
    );
  });

  await workers[0]!.reply("bands");

  expect(workers).toHaveLength(1);
  expect(chart.table("Work per 1% of plan used")).toHaveLength(4);
});

it("keeps no bands of a worker cancelled by a limit switch", async () => {
  const chart = mount();
  const first = syntheticRow(changed);
  await chart.reply(first);
  await chart.choose("Plan limit", "seven_day");
  await workers[0]!.reply("bands");

  await chart.choose("Plan limit", "five_hour");
  expect(chart.table("Work per 1% of plan used")).toEqual([]);
  await chart.reply(first);
  expect(workers).toHaveLength(2);
});

it("shows a possible change on its day, without splitting the level", async () => {
  const chart = mount();
  // Its second model's cache writes look dearer on one day, not surely enough.
  const data = vectors.find((v) => v.name === "secondModel")!
    .response as UsageCapacityResponse;
  await chart.reply(data.row);
  await workers[0]!.reply("bands");
  const { result } = fitCapacity(data);
  if (result.outcome !== "fit" || !result.possible)
    throw new Error("Expected a possible change");
  const index = data.row.days.findIndex(
    (day) => day.start === result.possible!.at,
  );
  const label = /^Possible change: Opus cache write cost ×[\d.]+, \d\d%$/;

  expect(chart.legend()).toContain("Possible change");
  expect(chart.legend()).not.toContain("Change");
  expect(periods(chart.root)).toBeUndefined();
  await chart.hover(index);
  expect(chart.tooltip()).toContainEqual(expect.stringMatching(label));
  const rows = chart.table("Work per 1% of plan used");
  expect(rows[index + 1]!.at(-1)).toMatch(label);
  expect(rows.filter((row) => row.at(-1)!.includes("Possible"))).toHaveLength(
    1,
  );
  await chart.hover(index - 1);
  expect(chart.tooltip().join()).not.toContain("Possible change");
});

it("has no possible change in the legend without one", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");

  expect(chart.legend()).toContain("Change");
  expect(chart.legend()).not.toContain("Possible change");
});

/** Allowance and cache read cost both change on day 24. */
const twoChanges: Design = {
  seed: 7,
  days: 48,
  noise: 0.1,
  spread: 1.15,
  changes: [{ at: 24, allowance: 4, costs: { cacheRead: 0.1 } }],
};

it("shows every change of a day with its range", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(twoChanges));
  await workers[0]!.reply("bands");
  await chart.hover(24);

  const allowance = /Allowance ×[\d.]+ \(80% range ×[\d.]+ to ×[\d.]+\)/;
  const cacheRead = /Cache read cost ×[\d.]+ \(80% range ×[\d.]+ to ×[\d.]+\)/;
  const note = chart.table("Work per 1% of plan used")[25]!.at(-1)!;
  for (const text of [chart.tooltip().join(" "), note]) {
    expect(text).toMatch(allowance);
    expect(text).toMatch(cacheRead);
  }
});

/** The periods the cost table can be picked for. */
const periods = (root: HTMLElement) =>
  [...root.querySelectorAll("label")]
    .find((label) => label.textContent.startsWith("Period"))
    ?.querySelector("select");

it("has no period select with only one period", async () => {
  const chart = mount();
  await chart.reply(syntheticRow({ seed: 11, days: 30 }));
  await workers[0]!.reply("bands");

  expect(chart.costs()).toContain("current period");
  expect(periods(chart.root)).toBeUndefined();
});

it("picks an earlier period, previews the hovered one and returns", async () => {
  const chart = mount();
  // Input appears only from the change on: it is blank before it.
  const row = syntheticRow(changed);
  for (const day of row.days.slice(0, 24))
    for (const block of day.blocks)
      for (const tokens of block.tokens) tokens.input = 0;
  await chart.reply(row);
  await workers[0]!.reply("bands");

  const select = periods(chart.root)!;
  const [earlier, current] = [...select.options];
  expect(select.value).toBe(current!.value);
  expect(earlier!.textContent).toMatch(/\d.*–.*\d/);
  const currentCosts = chart.costs();

  await chart.choose("Period", earlier!.value);
  const earlierCosts = chart.costs();
  expect(earlierCosts).not.toContain("current");
  const input = () =>
    chart.root.querySelector(
      'table[aria-label="Cost by model and token kind"] tbody td',
    )!;
  expect(input().querySelector(".usage-capacity-hidden")!.textContent).toBe(
    "No tokens of this kind on this period's days used for the fit",
  );

  await chart.hover(27);
  expect(chart.costs()).toBe(currentCosts);
  await chart.hover(null);
  expect(chart.costs()).toBe(earlierCosts);
});

it("returns to the current period on another limit", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");
  await chart.choose("Plan limit", "seven_day");
  await chart.reply(syntheticRow({ ...changed, id: "seven_day" }));
  await workers[1]!.reply("bands");

  // Both limits are fitted, with the same periods: each shows at once.
  await chart.choose("Period", periods(chart.root)!.options[0]!.value);
  expect(chart.costs()).not.toContain("current");
  await chart.choose("Plan limit", "five_hour");
  expect(chart.costs()).toContain("current");
});

it("returns to the current period when a refit drops the picked one", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  await chart.reply(syntheticRow(changed), { next });
  await workers[0]!.reply("bands");
  await chart.choose("Period", periods(chart.root)!.options[0]!.value);

  at(next);
  await actStep(() => {
    chart.render({ claude: usage(1) });
  });
  // The same days a day later: every period starts elsewhere.
  const moved = syntheticRow(changed);
  for (const day of moved.days) {
    day.start += DAY;
    day.end += DAY;
  }
  await chart.reply(moved, { next: next + 3 * HOUR });
  await workers[1]!.reply("bands");

  const select = periods(chart.root)!;
  expect(select.value).toBe(select.options[1]!.value);
  expect(chart.costs()).toContain("current");
});

/** A fitted chart whose pointer rests on a day of the earlier period. */
async function hovering() {
  const { next, at } = beforeNext();
  const chart = mount();
  await chart.reply(syntheticRow(changed), { next });
  await workers[0]!.reply("level");
  await chart.hover(4);
  expect(chart.costs()).not.toContain("current");
  /** Asks again, and answers with the row. */
  const refit = async (row: UsageCapacityRow) => {
    at(next);
    await actStep(() => {
      chart.render({ claude: usage(row.days.length) });
    });
    await chart.reply(row, { next });
    await workers.at(-1)!.reply("level");
    await chart.plot();
  };
  return { chart, refit };
}

it("keeps the hovered day and period while results update", async () => {
  const { chart, refit } = await hovering();
  const day = chart.tooltip();
  const preview = chart.costs();

  await workers[0]!.reply("bands");
  await chart.plot();
  expect(chart.costs()).toBe(preview);
  expect(chart.tooltip()).not.toEqual(day);
  expect(chart.tooltip()[0]).toBe(day[0]);

  await chart.choose("Unit", "raw");
  await chart.plot();
  expect(chart.costs()).toBe(preview);
  expect(chart.tooltip().join()).toContain("Raw MTok");

  await refit(syntheticRow({ ...changed, days: 31 }));
  expect(plots.filter((p) => p.alive)).toHaveLength(1);
  expect(chart.costs()).not.toContain("current");
  expect(chart.tooltip().length).toBeGreaterThan(0);

  await chart.hover(null);
  expect(chart.tooltip()).toEqual([]);
  expect(chart.costs()).toContain("current period");
});

it("forgets a hovered day that a refit drops", async () => {
  const { chart, refit } = await hovering();
  const without = syntheticRow(changed);
  without.days.splice(4, 1);

  await refit(without);
  expect(chart.tooltip()).toEqual([]);
  expect(chart.costs()).toContain("current period");
  await refit(syntheticRow({ ...changed, days: 31 }));
  expect(chart.tooltip()).toEqual([]);
});

it("forgets a dropped period when a later refit restores it", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  await chart.reply(syntheticRow(changed), { next });
  await workers[0]!.reply("bands");
  await chart.choose("Period", periods(chart.root)!.options[0]!.value);

  const refit = async (shift: number, updatedAt: number) => {
    at(next);
    await actStep(() => {
      chart.render({ claude: usage(updatedAt) });
    });
    const row = syntheticRow(changed);
    for (const day of row.days) {
      day.start += shift;
      day.end += shift;
    }
    await chart.reply(row, { next });
    if (workers.at(-1)!.request) await workers.at(-1)!.reply("bands");
  };
  await refit(DAY, 1);
  expect(chart.costs()).toContain("current period");
  await refit(0, 2);
  expect(periods(chart.root)!.value).toBe(
    periods(chart.root)!.options[1]!.value,
  );
  expect(chart.costs()).toContain("current period");
});

const failRequest = (chart: ReturnType<typeof mount>) =>
  actStep(() => {
    chart.requests.at(-1)!.resolve(new Response(null, { status: 503 }));
  });

it("calculates again while a failed request is retried", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  await failRequest(chart);
  at(next + 100);
  await actStep(() => {
    chart.render({ claude: usage(1) });
  });
  expect(chart.requests).toHaveLength(2);
  expect(chart.alert()).toBeUndefined();
  expect(chart.text()).toContain("Calculating…");
});

it("asks without the old error on returning to a failed request", async () => {
  const chart = mount();
  await failRequest(chart);
  await chart.choose("Plan limit", "seven_day");
  await chart.choose("Plan limit", "five_hour");
  expect(chart.alert()).toBeUndefined();
  expect(chart.text()).toContain("Calculating…");
});

it("fits again, without the old error, on returning to a failed fit", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.fail();
  await chart.choose("Plan limit", "seven_day");
  await chart.choose("Plan limit", "five_hour");
  expect(chart.alert()).toBeUndefined();
  expect(chart.text()).toContain("Calculating…");
  await chart.reply(syntheticRow(changed));
  expect(workers).toHaveLength(2);
  expect(chart.alert()).toBeUndefined();
});

it("keeps the latest complete fit while refitting a revisited limit", async () => {
  const { next, at } = beforeNext();
  const chart = mount();
  await chart.reply(syntheticRow(changed), { next });
  await workers[0]!.reply("bands");
  at(next);
  await actStep(() => {
    chart.render({ claude: usage(1) });
  });
  await chart.reply(syntheticRow({ ...changed, days: 31 }), { next: next + 5 });
  await workers[1]!.reply("bands");
  await chart.choose("Plan limit", "seven_day");
  await chart.choose("Plan limit", "five_hour");
  await chart.reply(syntheticRow({ ...changed, days: 32 }), { next: next + 5 });
  expect(workers).toHaveLength(3);
  expect(chart.table("Work per 1% of plan used")).toHaveLength(32);
});

it("gives days outside the fitted ones the nearest period", async () => {
  const chart = mount();
  const row = syntheticRow(changed);
  row.days[0]!.suspect = true;
  row.days[29]!.suspect = true;
  await chart.reply(row);
  await workers[0]!.reply("bands");
  const current = chart.costs();
  const rows = chart.table("Work per 1% of plan used");
  expect(rows[1]![5]).toBe(rows[2]![5]);
  expect(rows[1]![5]).not.toBe("");
  expect(rows[30]![5]).toBe(rows[29]![5]);
  expect(rows[30]![5]).not.toBe("");
  await chart.choose("Period", periods(chart.root)!.options[0]!.value);
  await chart.hover(29);
  expect(chart.tooltip()).toContain(`Level ${rows[30]![5]}`);
  expect(chart.costs()).toBe(current);
  await chart.choose("Period", periods(chart.root)!.options[1]!.value);
  await chart.hover(0);
  expect(chart.tooltip()).toContain(`Level ${rows[1]![5]}`);
  expect(chart.costs()).not.toContain("current");
});

it("clears the hover on returning to a fitted limit", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");
  await chart.hover(3);
  await chart.choose("Plan limit", "seven_day");
  await chart.choose("Plan limit", "five_hour");
  await chart.plot();
  await actStep();
  expect(chart.tooltip()).toEqual([]);
  expect(chart.costs()).toContain("current period");
});

it("keeps the hovered day and period across a theme change", async () => {
  const { chart } = await hovering();
  const tooltip = chart.tooltip();
  const costs = chart.costs();
  const before = await chart.plot();

  await actStep(() => {
    chart.render({}, "light");
  });
  expect(await chart.plot()).not.toBe(before);
  expect(chart.tooltip()).toEqual(tooltip);
  expect(chart.costs()).toBe(costs);
});

it("counts no message received before a limit was chosen", async () => {
  const { next, at } = beforeNext();
  at(next);
  const chart = mount();

  // Behind the clock already at the start, as for a browser that is ahead.
  await chart.reply(syntheticRow(changed), { next: next - 2 });
  expect(chart.requests).toHaveLength(1);
});

it("shows a fitted limit in the render that returns to it", async () => {
  const chart = mount();
  await chart.reply(syntheticRow(changed));
  await workers[0]!.reply("bands");
  await chart.choose("Plan limit", "seven_day");
  await chart.reply(syntheticRow({ ...changed, id: "seven_day" }));
  await workers[1]!.reply("bands");

  // Also what is gone again once the effects of that render have run.
  const added: Node[] = [];
  const observer = new MutationObserver((records) => {
    added.push(...records.flatMap((record) => [...record.addedNodes]));
  });
  observer.observe(chart.root, { childList: true, subtree: true });
  await chart.choose("Plan limit", "five_hour");
  observer.disconnect();

  expect(chart.table("Work per 1% of plan used")).toHaveLength(31);
  expect(added.map((node) => node.textContent)).not.toContain("Calculating…");
});
