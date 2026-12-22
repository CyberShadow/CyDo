// @vitest-environment jsdom

import { describe, expect, it, vi } from "vitest";
import { h } from "preact";
import renderToString from "preact-render-to-string";
import type { AgentUsageMessage } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import {
  AccountUsage,
  computeUsagePaceRatio,
  loginExpiryWarning,
  percentUsageFillColor,
  usageFillColor,
  usagePercent,
} from "./AccountUsage";

function renderUsage(props: Partial<Parameters<typeof AccountUsage>[0]> = {}) {
  return renderToString(h(AccountUsage, { usageModel: "", ...props }));
}

describe("usage pace", () => {
  it("colors usage by pace ratio thresholds", () => {
    const now = 1_700_000_000;
    const fiveHour = 5 * 60 * 60;

    const green = usageFillColor(0.5, now + fiveHour, fiveHour, now);
    const yellow = usageFillColor(
      20,
      now + fiveHour - fiveHour * 0.2,
      fiveHour,
      now,
    );
    const red = usageFillColor(
      95,
      now + fiveHour - fiveHour * 0.2,
      fiveHour,
      now,
    );

    expect(green).toBe("rgb(76, 175, 80)");
    expect(yellow).toBe("rgb(242, 153, 74)");
    expect(red).toBe("rgb(220, 67, 67)");
  });

  it("computes pace ratio using elapsed window progress", () => {
    const now = 1_700_000_000;
    const week = 7 * 24 * 60 * 60;
    const ratio = computeUsagePaceRatio(70, now + week * 0.5, week, now);
    expect(ratio).toBeCloseTo(1.4, 3);
  });

  it("treats missing utilization as unknown", () => {
    expect(usagePercent({ kind: "percent" })).toBeNull();
  });
});

type UsageRow = AgentUsageMessage["rows"][number];

const fiveHour: UsageRow = {
  id: "five_hour",
  label: "5h",
  measure: { kind: "percent" },
  observed_at: 1_700_000_000,
  period_seconds: 18_000,
};
const week: UsageRow = {
  id: "seven_day",
  label: "Week",
  measure: { kind: "percent" },
  observed_at: 1_700_000_000,
  period_seconds: 604_800,
};
const fable: UsageRow = {
  id: "model_scoped:Fable",
  label: "Fable weekly",
  models: ["fable"],
  measure: { kind: "percent" },
  observed_at: 1_700_000_000,
  period_seconds: 604_800,
};

function usageMessage(...rows: UsageRow[]): AgentUsageMessage {
  return {
    type: "agent_usage",
    agent: "claude",
    provider_account_label: "claude",
    updated_at: 1_700_000_000,
    rows,
  };
}

function usageLabels(html: string): string[] {
  return Array.from(
    html.matchAll(/class="account-usage-label">([^<]+)<\/span>/g),
    (match) => match[1]!,
  );
}

describe("AccountUsage", () => {
  const roots = ownedRoots();

  it("updates model limits when usageModel changes with the same account usage", () => {
    const root = roots.create();
    const resetsAt = 1_700_604_800;
    const weekTitle = `Week: 25.0%, resets: ${new Date(resetsAt * 1000).toLocaleString()}`;
    const accountUsage = usageMessage(
      {
        ...week,
        resets_at: resetsAt,
        measure: { kind: "percent", utilization: 25 },
      },
      { ...fable, measure: { kind: "percent", utilization: 40 } },
    );
    const labels = () =>
      Array.from(
        root.querySelectorAll(".account-usage-label"),
        (label) => label.textContent,
      );
    const weekTooltip = () =>
      Array.from(root.querySelectorAll(".account-usage-row"))
        .find(
          (row) =>
            row.querySelector(".account-usage-label")?.textContent === "Week",
        )
        ?.getAttribute("title");

    roots.render(h(AccountUsage, { accountUsage, usageModel: "sonnet" }), root);
    expect(labels()).toEqual(["Week"]);
    expect(weekTooltip()).toBe(`${weekTitle}\nOther limits: Fable weekly 40%`);

    roots.render(h(AccountUsage, { accountUsage, usageModel: "fable" }), root);
    expect(labels()).toEqual(["Week", "Fable weekly"]);
    expect(weekTooltip()).toBe(weekTitle);
  });

  it("omits the usage section when no window has been reported", () => {
    const html = renderUsage({ accountUsage: usageMessage() });

    expect(html).not.toContain("Account usage");
  });

  it("shows a refresh error with its full message when no rows are available", () => {
    const root = roots.create();
    const error = "Claude usage response is missing resets_at";
    const accountUsage = { ...usageMessage(), error };
    roots.render(h(AccountUsage, { accountUsage, usageModel: "" }), root);

    const message = root.querySelector(".sidebar-account .account-usage-error");
    expect(message?.textContent).toBe(`usage unavailable: ${error}`);
    expect(message?.getAttribute("title")).toBe(error);
  });

  it("keeps the previous usage bar visible during a refresh failure", () => {
    const html = renderUsage({
      accountUsage: {
        ...usageMessage({
          ...fiveHour,
          measure: { kind: "percent", utilization: 42 },
        }),
        error: "Usage request failed",
      },
    });

    expect(html).toContain("usage unavailable: Usage request failed");
    expect(usageLabels(html)).toEqual(["5h"]);
    expect(html).toContain('class="account-usage-value">42%</span>');
  });

  it("removes the error message when usage recovers", () => {
    const root = roots.create();
    const accountUsage = usageMessage(fiveHour);
    roots.render(
      h(AccountUsage, {
        accountUsage: { ...accountUsage, error: "Usage request failed" },
        usageModel: "",
      }),
      root,
    );
    expect(root.querySelector(".account-usage-error")).not.toBeNull();

    roots.render(h(AccountUsage, { accountUsage, usageModel: "" }), root);
    expect(root.querySelector(".account-usage-error")).toBeNull();
    expect(root.querySelector(".account-usage-label")?.textContent).toBe("5h");
  });

  it("renders used share with pace coloring by default", () => {
    const html = renderUsage({
      accountUsage: usageMessage(
        { ...fiveHour, measure: { kind: "percent", utilization: 42 } },
        week,
      ),
    });

    expect(html).toContain('title="5h: 42.0%"');
    expect(html).toContain(
      'style="width:42%;background-color:rgb(220, 67, 67);"',
    );
    expect(html).toContain('class="account-usage-value">42%</span>');
  });

  it("renders sub-one-percent utilization as a percentage", () => {
    const html = renderUsage({
      accountUsage: usageMessage({
        ...fiveHour,
        measure: { kind: "percent", utilization: 0.5 },
      }),
    });

    expect(html).toContain('class="account-usage-value">1%</span>');
  });

  it("keeps a model window visible after its reset", () => {
    const now = Date.now() / 1000;
    const html = renderUsage({
      usageModel: "fable",
      accountUsage: usageMessage(
        { ...fiveHour, measure: { kind: "percent", utilization: 42 } },
        { ...fable, resets_at: now - 3600 },
      ),
    });

    expect(html).toContain('title="Fable weekly: unknown, resets:');
    expect(html).toContain('class="account-usage-label">Fable weekly</span>');
  });

  it("renders the reported account windows when there are no model windows", () => {
    const html = renderUsage({
      accountUsage: usageMessage(
        { ...fiveHour, measure: { kind: "percent", utilization: 42 } },
        week,
      ),
    });

    expect(usageLabels(html)).toEqual(["5h", "Week"]);
  });

  it.each([
    ["fable", ["5h", "Week", "Fable weekly"]],
    ["opus", ["5h", "Week"]],
    ["", ["5h", "Week"]],
  ] as const)("shows applicable limits for model %j", (usageModel, labels) => {
    const root = roots.create();
    const accountUsage = usageMessage(fiveHour, week, {
      ...fable,
      measure: { kind: "percent", utilization: 40 },
    });
    roots.render(h(AccountUsage, { accountUsage, usageModel }), root);

    const rows = Array.from(root.querySelectorAll(".account-usage-row"));
    expect(
      rows.map((row) => row.querySelector(".account-usage-label")?.textContent),
    ).toEqual(labels);
    const sharedTitles = ["5h: unknown", "Week: unknown"];
    const expectedTitles =
      usageModel === "fable"
        ? [...sharedTitles, "Fable weekly: 40.0%"]
        : sharedTitles.map(
            (title) => `${title}\nOther limits: Fable weekly 40%`,
          );
    expect(rows.map((row) => row.getAttribute("title"))).toEqual(
      expectedTitles,
    );
  });

  it("renders rows in wire order", () => {
    const html = renderUsage({
      usageModel: "fable",
      accountUsage: usageMessage(
        {
          ...fable,
          measure: { kind: "percent", utilization: 20 },
          period_seconds: 3600,
        },
        { ...week, measure: { kind: "percent", utilization: 30 } },
        { ...fiveHour, measure: { kind: "percent", utilization: 42 } },
      ),
    });

    expect(usageLabels(html)).toEqual(["Fable weekly", "Week", "5h"]);
  });

  it.each([
    [18_000, "rgb(242, 153, 74)"],
    [undefined, "rgb(220, 67, 67)"],
  ])("colors usage with period %s", (period, color) => {
    const now = 1_700_000_000;
    const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
    try {
      const html = renderUsage({
        usageModel: "fable",
        accountUsage: usageMessage({
          ...fable,
          period_seconds: period,
          resets_at: now + 9000,
          measure: { kind: "percent", utilization: 60 },
        }),
      });

      expect(html).toContain(`style="width:60%;background-color:${color};"`);
    } finally {
      clock.mockRestore();
    }
  });

  it.each([
    [0, "rgb(0, 255, 0)"],
    [25, "rgb(128, 255, 0)"],
    [50, "rgb(255, 255, 0)"],
    [75, "rgb(255, 128, 0)"],
    [100, "rgb(255, 0, 0)"],
  ])("maps %i%% used to %s in percent mode", (used, color) => {
    expect(percentUsageFillColor(used)).toBe(color);
  });

  it.each([
    ["pace", "rgb(220, 67, 67)"],
    ["percent", "rgb(214, 255, 0)"],
  ] as const)(
    "renders remaining share with %s coloring based on used share",
    (coloring, color) => {
      const html = renderUsage({
        accountUsage: usageMessage({
          ...fiveHour,
          measure: { kind: "percent", utilization: 42 },
        }),
        ui: { usage: { coloring, remaining: true } },
      });

      expect(html).toContain('title="5h: 58.0% remaining"');
      expect(html).toContain(`style="width:58%;background-color:${color};"`);
      expect(html).toContain('class="account-usage-value">58%</span>');
    },
  );

  it("shows unknown usage when the only reported window has reset", () => {
    const now = 1_700_000_000;
    const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
    try {
      const html = renderUsage({
        accountUsage: usageMessage({ ...fiveHour, resets_at: now - 60 }),
      });

      expect(html).toContain('title="Account usage"');
      expect(html).toMatch(
        /title="5h: unknown, resets:[^"]*"[^>]*>.*?class="account-usage-value">--<\/span>/,
      );
    } finally {
      clock.mockRestore();
    }
  });
});

describe("loginExpiryWarning", () => {
  const now = Date.parse("2026-11-10T12:00:00Z");

  it("stays quiet while the login has more than ten days left", () => {
    expect(loginExpiryWarning("2026-11-21T12:00:00Z", now)).toBeNull();
    expect(loginExpiryWarning(undefined, now)).toBeNull();
  });

  it("counts the remaining days, rounding up", () => {
    expect(loginExpiryWarning("2026-11-12T12:31:33Z", now)).toBe(
      "Login expires in 3 days",
    );
    expect(loginExpiryWarning("2026-11-10T13:00:00Z", now)).toBe(
      "Login expires in 1 day",
    );
  });

  it("says when the login has expired", () => {
    expect(loginExpiryWarning("2026-11-09T12:00:00Z", now)).toBe(
      "Login expired",
    );
  });
});
