import { afterAll, expect, it, vi } from "vitest";
import {
  expect as probeExpect,
  ProbeView,
  rescope,
  UnsupportedProbeOperation,
  VisibleAmbiguity,
  VisibleHidden,
  type ProbeLocator,
} from "./locator";
import {
  locatorCases,
  type LocatorFilter,
  type LocatorOutcome,
  type LocatorStep,
} from "./locatorCases";
import { closeSnapshots, snapshot } from "./snapshot";

vi.mock("./rescopeLedger.json", () => ({
  default: { fixture: "src/headless/locator.test.ts:25:10" },
}));

function waiveAtFixtureSite(locator: ProbeLocator) {
  const waive: (locator: ProbeLocator, id: string) => ProbeLocator = rescope;
  return waive(locator, "fixture");
}

class UnsatisfiedAssertion extends Error {}

const errors = {
  strict: /strict mode violation/,
  UnsupportedProbeOperation,
  VisibleAmbiguity,
  VisibleHidden,
};

function build(view: ProbeView, steps: LocatorStep[]): ProbeLocator {
  function filter(options?: LocatorFilter) {
    return {
      hasText: options?.hasText,
      has: options?.has && build(view, options.has),
    };
  }

  let locator: ProbeLocator | undefined;
  for (const step of steps) {
    const scope = locator ?? view;
    switch (step[0]) {
      case "locator":
        locator = scope.locator(step[1], filter(step[2]));
        break;
      case "getByText":
        locator = scope.getByText(step[1], step[2]);
        break;
      default:
        if (!locator) throw new Error("Expected a locator before " + step[0]);
        switch (step[0]) {
          case "filter":
            locator = locator.filter(filter(step[1]));
            break;
          case "nth":
            locator = locator.nth(step[1]);
            break;
          case "rescope":
            locator = waiveAtFixtureSite(locator);
            break;
          default:
            locator = locator[step[0]]();
        }
    }
  }
  if (!locator) throw new Error("Empty locator chain");
  return locator;
}

async function run(
  locator: ProbeLocator,
  outcome: LocatorOutcome & { op: Exclude<LocatorOutcome["op"], "property"> },
) {
  const match = probeExpect(locator);
  const [first, second] = outcome.args ?? [];
  switch (outcome.op) {
    case "ids": {
      const ids = [];
      const count = await locator.count();
      for (let index = 0; index < count; index++)
        ids.push(await locator.nth(index).getAttribute("id"));
      return ids;
    }
    case "allTextContents":
      return locator.allTextContents();
    case "count":
    case "textContent":
    case "isVisible":
      return locator[outcome.op]();
    case "getAttribute":
      return locator.getAttribute(first as string);
    case "waitFor":
      return locator.waitFor({ state: "visible" });
    case "toBeVisible":
      return (outcome.not ? match.not : match).toBeVisible();
    case "toHaveCount":
      return match.toHaveCount(first as number);
    case "toHaveText":
    case "toContainText":
      return match[outcome.op](first as string | RegExp);
    case "toHaveAttribute":
      return match.toHaveAttribute(first as string, second as string | RegExp);
    case "toBeEnabled":
    case "toBeDisabled":
      return match[outcome.op]();
  }
}

afterAll(closeSnapshots);

it.each(locatorCases)("$name", async ({ html, chain, pane, node, scope }) => {
  if (node.op === "property") {
    const [step] = chain;
    if (chain.length !== 1 || step?.[0] !== "locator" || step[2])
      throw new Error("A DOM property case requires one plain CSS locator");
    const matches = snapshot(html).document.querySelectorAll(step[1]);
    expect(matches).toHaveLength(1);
    expect(Reflect.get(matches[0]!, node.args![0] as string)).toEqual(
      node.value,
    );
    return;
  }

  // A static snapshot cannot change between polls. Distinguish a false
  // predicate from a strictness or policy error without waiting for a timeout.
  const view = new ProbeView(
    async (label, find) => {
      const result = await find();
      if (result === false || result === undefined)
        throw new UnsatisfiedAssertion(
          typeof label === "string" ? label : label(),
        );
      return result;
    },
    () => html,
    pane,
    undefined,
    scope,
  );
  const result = run(build(view, chain), { ...node, op: node.op });
  if (node.error) await expect(result).rejects.toThrow(errors[node.error]);
  else if (node.pass === false)
    await expect(result).rejects.toThrow(UnsatisfiedAssertion);
  else if ("value" in node) expect(await result).toEqual(node.value);
  else await result;
});

function scriptedView(...snapshots: string[]) {
  let renders = 0;
  const view = new ProbeView(
    async (label, find) => {
      for (let i = 0; i < snapshots.length; i++) {
        const found = await find();
        if (found !== undefined && found !== false) return found;
      }
      throw new Error("Scripted view exhausted " + String(label));
    },
    () => snapshots[renders++]!,
  );
  return { view, renders: () => renders };
}

it.each([
  "internal:role=button",
  'internal:testid=[data-testid="target"s]',
  'internal:label="target"s',
  "xpath=//button",
  "text=target",
  'button >> internal:and="button"',
  'button >> internal:or="button"',
  'button >> internal:chain="button"',
  "button >> visible=true",
  "button:right-of(#a)",
  "button:not(:visible)",
  "button:has(span:visible)",
  "button:is(:visible)",
])("rejects unsupported selector %s", async (selector) => {
  const { view } = scriptedView("<button>target</button>");
  await expect(view.locator(selector).count()).rejects.toThrow(
    UnsupportedProbeOperation,
  );
});

it("rejects a visible step inside a relative has query", async () => {
  const { view } = scriptedView("<div><button>target</button></div>");
  await expect(
    view.locator("div", { has: view.locator("button:visible") }).count(),
  ).rejects.toThrow(UnsupportedProbeOperation);
});

it("delegates cross-view has validation to Playwright", () => {
  const first = scriptedView("<div><button>target</button></div>").view;
  const second = scriptedView("<button>target</button>").view;
  expect(() => first.locator("div", { has: second.locator("button") })).toThrow(
    /same frame/,
  );
});

it("uses self-filters before checking visible ambiguity", async () => {
  const { view } = scriptedView(
    '<div id="a" class="row">first</div><div id="b" class="row"><b>second</b></div>',
    '<div id="a" class="row">first</div><div id="b" class="row"><b>second</b></div>',
  );
  const row = view
    .locator(".row:visible")
    .filter({ hasText: "second" })
    .filter({ has: view.locator("b") })
    .first();
  expect(await row.getAttribute("id")).toBe("b");
});

it("refreshes the snapshot on each assertion sample", async () => {
  const { view, renders } = scriptedView("<b>pending</b>", "<b>ready</b>");
  await probeExpect(view.locator("b")).toHaveText("ready");
  expect(renders()).toBe(2);
});

it("stops waiting immediately on a strictness violation", async () => {
  const { view, renders } = scriptedView(
    "<b>pending</b>",
    "<b>ready</b><b>ready</b>",
    "<b>ready</b>",
  );
  await expect(
    probeExpect(view.locator("b")).toHaveText("ready"),
  ).rejects.toThrow(/strict mode violation/);
  expect(renders()).toBe(2);
});

it("stops waiting immediately on a visible step ambiguity", async () => {
  const { view, renders } = scriptedView(
    "<b>pending</b>",
    "<b>ready</b><b>ready</b>",
    "<b>ready</b>",
  );
  await expect(
    probeExpect(
      view.locator("b:visible", { hasText: "ready" }).first(),
    ).toBeVisible(),
  ).rejects.toThrow(VisibleAmbiguity);
  expect(renders()).toBe(2);
});

it("stops waiting immediately on a markup-hidden match", async () => {
  const { view, renders } = scriptedView(
    "<b>pending</b>",
    "<div hidden><b>ready</b></div>",
    "<b>ready</b>",
  );
  await expect(
    probeExpect(view.locator("b", { hasText: "ready" })).toBeVisible(),
  ).rejects.toThrow(VisibleHidden);
  expect(renders()).toBe(2);
});

it("waits for absence while the matching element is present", async () => {
  const { view, renders } = scriptedView("<b>present</b>", "<i>gone</i>");
  await probeExpect(view.locator("b")).not.toBeVisible();
  expect(renders()).toBe(2);
});

it("rejects markup-hidden rows when checking transcript absence", async () => {
  const { view } = scriptedView(
    '<div class="message-list"><div class="message user-message pending" hidden>Queued</div></div>',
  );
  await expect(
    probeExpect(
      view.locator(".message.user-message.pending"),
    ).not.toBeVisible(),
  ).rejects.toThrow(VisibleHidden);
});

it("requires strict uniqueness even for a negative visibility assertion", async () => {
  const { view } = scriptedView("<b>present</b><b>present</b>");
  await expect(
    probeExpect(view.locator("b")).not.toBeVisible(),
  ).rejects.toThrow(/strict mode violation/);
});

it("parses snapshots without installing happy-dom globals", async () => {
  await import("./render");
  const stub = globalThis.document;
  const parsed = snapshot("<b>snapshot</b>").document;
  expect(Object.is(parsed, stub)).toBe(false);
  expect(globalThis.document === stub).toBe(true);
  expect(() => stub.getElementById("id")).toThrow(
    /Unsupported render probe access/,
  );
});

it.each([
  ["hidden attribute", "<div hidden>CONTENT</div>"],
  ["display none", '<div style="display:none;">CONTENT</div>'],
  ["closed group", "<details><summary>Group</summary>CONTENT</details>"],
  ["desktop stylesheet", '<div class="tool-view-file">CONTENT</div>'],
])(
  "checks every background and project-memory rescope candidate under %s",
  async (_name, wrapper) => {
    const buildPane = (marker: string, classes: string) => {
      const node =
        '<b class="' +
        classes +
        '" data-testid="assistant-text">' +
        marker +
        "</b>";
      return (
        '<div id="pane">' + node + wrapper.replace("CONTENT", node) + "</div>"
      );
    };
    const buildView = (html: string) =>
      new ProbeView(
        async (_label, find) => {
          const value = await find();
          if (value === undefined || value === false)
            throw new UnsatisfiedAssertion();
          return value;
        },
        () => html,
        "#pane",
      );
    const reply = buildView(buildPane("Done.", "reply"));
    const replies = waiveAtFixtureSite(
      reply.activePane.locator('[data-testid="assistant-text"]:visible', {
        hasText: "Done.",
      }),
    );
    await expect(probeExpect(replies).toHaveCount(2)).rejects.toThrow(
      VisibleHidden,
    );
    const memory = buildView(buildPane("context-check-passed", "text-content"));
    const output = memory.activePane.locator(".text-content:visible", {
      hasText: "context-check-passed",
    });
    await expect(
      probeExpect(waiveAtFixtureSite(output.nth(1))).toBeVisible(),
    ).rejects.toThrow(VisibleHidden);
  },
);

it("authorizes a typed alias only at its ledgered call site", async () => {
  const view = new ProbeView(
    () => Promise.reject(new UnsatisfiedAssertion()),
    () => '<div id="pane"><b></b><b></b></div>',
    "#pane",
  );
  const locator = view.activePane.locator("b:visible");
  expect(() => rescope(locator, "unknown")).toThrow("Unknown V1 waiver");
  const unauthorized: typeof rescope = rescope;
  expect(() => unauthorized(locator, "fixture")).toThrow("not authorized");
  expect(await waiveAtFixtureSite(locator).count()).toBe(2);
});

it("retains the ambiguity guard for visible steps appended after a waiver", async () => {
  const view = new ProbeView(
    () => Promise.reject(new UnsatisfiedAssertion()),
    () => '<div id="pane"><b><i></i><i></i></b><b></b></div>',
    "#pane",
  );
  const locator = waiveAtFixtureSite(view.activePane.locator("b:visible"));
  await expect(locator.locator("i:visible").count()).rejects.toThrow(
    VisibleAmbiguity,
  );
});
