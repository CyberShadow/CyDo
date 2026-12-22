/** @vitest-environment jsdom */

import { render } from "preact";
import type { AlignedData } from "uplot";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { actStep, ownedRoots } from "../test-support/preactAct";
import { ThemeContext, useTheme } from "../useTheme";
import { UsageChart, type UsageChartSeries } from "./UsageChart";

type CursorRecorder = {
  bbox: { left: number };
  cursor: { idx: number; left: number; top: number };
  valToPos: (value: number) => number;
  posToIdx: (position: number) => number;
};

type RecordedOptions = {
  cursor: {
    move: (self: CursorRecorder, left: number, top: number) => [number, number];
  };
  hooks: { setCursor: ((self: CursorRecorder) => void)[] };
};

const plots = vi.hoisted(
  () =>
    [] as {
      theme?: string;
      canvas: HTMLElement;
      sizes: number[];
      options: RecordedOptions;
      data: AlignedData;
    }[],
);
vi.mock("uplot", () => ({
  default: class {
    static pxRatio = 1;
    static paths = { stepped: () => () => null };
    canvas = document.createElement("canvas");
    sizes: number[] = [];
    theme = document.documentElement.dataset.theme;
    constructor(
      readonly options: RecordedOptions,
      readonly data: AlignedData,
      target: HTMLElement,
    ) {
      target.append(this.canvas);
      plots.push(this);
    }
    setSize({ width }: { width: number }) {
      this.sizes.push(width);
    }
    setCursor() {}
    destroy() {
      this.canvas.remove();
    }
  },
}));

const roots = ownedRoots();
let resize: () => void;
beforeEach(() => {
  plots.length = 0;
  localStorage.setItem("theme", "dark");
  vi.stubGlobal(
    "ResizeObserver",
    class {
      constructor(callback: () => void) {
        resize = callback;
      }
      observe() {}
      disconnect() {}
    },
  );
});
afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.clear();
  delete document.documentElement.dataset.theme;
});

const series = (value: number): UsageChartSeries[] => [
  { label: "Plan", slot: 1, points: [[10, value]] },
];
const hoverAt = (left: number, pixelsPerSecond = 1) => {
  const { options, data } = plots.at(-1)!;
  const positions = Array.from(data[0], (time) => time * pixelsPerSecond);
  const posToIdx = (position: number) =>
    positions.reduce(
      (nearest, time, index) =>
        Math.abs(time - position) < Math.abs(positions[nearest]! - position)
          ? index
          : nearest,
      0,
    );
  const self: CursorRecorder = {
    bbox: { left: 0 },
    cursor: { idx: posToIdx(left), left, top: 5 },
    valToPos: (value) => value * pixelsPerSecond,
    posToIdx,
  };
  const [cursorLeft, top] = options.cursor.move(self, left, 5);
  self.cursor = { idx: posToIdx(cursorLeft), left: cursorLeft, top };
  void act(() => {
    options.hooks.setCursor[0]!(self);
  });
  return cursorLeft;
};
const tooltipGroups = (root: HTMLElement) =>
  Array.from(
    root.querySelectorAll<HTMLTimeElement>(".usage-chart-tooltip time"),
    (time) => ({
      time: time.dateTime,
      values: Array.from(
        time.parentElement!.querySelectorAll("strong"),
        (value) => value.textContent,
      ),
    }),
  );

const tooltipGroup = (timestamp: number, ...values: string[]) => ({
  time: new Date(timestamp * 1000).toISOString(),
  values,
});

const chart = (data: UsageChartSeries[]) => (
  <UsageChart
    title="Plan"
    mark="step"
    unit="%"
    from={0}
    to={100}
    series={data}
  />
);

it("redraws in the theme just applied to the document", async () => {
  let toggle!: () => void;
  const data = series(1);
  function App() {
    const { theme, toggleTheme } = useTheme();
    toggle = toggleTheme;
    return (
      <ThemeContext.Provider value={theme}>{chart(data)}</ThemeContext.Provider>
    );
  }
  roots.render(<App />, roots.create());
  await actStep();
  expect(plots.map(({ theme }) => theme)).toEqual(["dark"]);
  void act(() => {
    toggle();
  });
  expect(plots.map(({ theme }) => theme)).toEqual(["dark", "light"]);
});

it("keeps the plot across rerenders and resizes, and replaces it in the same commit as its data", async () => {
  const root = roots.create();
  const data = series(1);
  let update!: (n: number) => void;
  function Parent({ data }: { data: UsageChartSeries[] }) {
    update = useState(0)[1];
    return chart(data);
  }
  roots.render(<Parent data={data} />, root);
  await actStep();
  void act(() => {
    update(1);
  });
  Object.defineProperty(plots[0]!.canvas.parentElement!, "clientWidth", {
    value: 640,
  });
  resize();
  expect(plots).toHaveLength(1);
  expect(plots[0]!.sizes).toEqual([640]);
  void act(() => {
    render(<Parent data={series(2)} />, root);
    // Passive effects have not run yet.
    expect(plots).toHaveLength(2);
    expect([...root.querySelectorAll("canvas")]).toEqual([plots[1]!.canvas]);
  });
});

it("creates no plot when unmounted before uPlot loads", async () => {
  const root = roots.create();
  roots.render(chart(series(1)), root);
  roots.render(null, root);
  await actStep();
  expect(plots).toHaveLength(0);
});

it("shows a held line at another series' sample and keeps the tooltip across rerenders", async () => {
  const root = roots.create();
  const data: UsageChartSeries[] = [
    {
      label: "Held",
      slot: 1,
      points: [
        [10, 73],
        [90, 73],
        [91, null],
      ],
    },
    { label: "Other", slot: 2, points: [[50, 33]] },
  ];
  let update!: (n: number) => void;
  function Parent() {
    update = useState(0)[1];
    return chart(data);
  }
  roots.render(<Parent />, root);
  await actStep();
  expect(hoverAt(51)).toBe(50);
  expect(tooltipGroups(root)).toEqual([tooltipGroup(50, "73 %", "33 %")]);
  void act(() => {
    update(1);
  });
  expect(tooltipGroups(root)).toEqual([tooltipGroup(50, "73 %", "33 %")]);
  expect(hoverAt(91)).toBe(90);
  expect(tooltipGroups(root)).toEqual([tooltipGroup(90, "73 %")]);
});

it("leaves the crosshair at the pointer in a gap and reaches markers from either side", async () => {
  const root = roots.create();
  roots.render(
    chart([
      {
        label: "Plan",
        slot: 1,
        points: [
          [10, 73],
          [20, 73],
          [21, null],
          [140, 33],
        ],
      },
    ]),
    root,
  );
  await actStep();
  const tooltip = () =>
    root.querySelector(".usage-chart-tooltip strong")?.textContent;

  expect(hoverAt(22)).toBe(20);
  expect(tooltip()).toBe("73 %");
  expect(hoverAt(75)).toBe(75);
  expect(tooltip()).toBeUndefined();
  expect(hoverAt(100)).toBe(100);
  expect(tooltip()).toBeUndefined();
  for (const pointer of [138, 142]) {
    expect(hoverAt(pointer)).toBe(140);
    expect(tooltip()).toBe("33 %");
  }
});

it("groups neighbouring values that occurred hours apart by their own timestamps", async () => {
  const root = roots.create();
  roots.render(
    chart([
      {
        label: "Early",
        slot: 1,
        points: [
          [3600, 73],
          [7200, null],
        ],
      },
      {
        label: "Late",
        slot: 2,
        points: [
          [7200, null],
          [10800, 33],
        ],
      },
    ]),
    root,
  );
  await actStep();

  for (const pointer of [1.3, 1.15]) {
    expect(hoverAt(pointer, 1 / 7200)).toBe(1.5);
    expect(tooltipGroups(root)).toEqual([
      tooltipGroup(3600, "73 %"),
      tooltipGroup(10800, "33 %"),
    ]);
  }
});

it("uses the dot's timestamp from both sides when the nearest sample is a gap marker", async () => {
  const root = roots.create();
  roots.render(
    chart([
      {
        label: "Dot",
        slot: 1,
        points: [
          [0, null],
          [3600, 42],
          [7200, null],
        ],
      },
    ]),
    root,
  );
  await actStep();

  for (const pointer of [0, 2]) {
    expect(hoverAt(pointer, 1 / 3600)).toBe(1);
    expect(tooltipGroups(root)).toEqual([tooltipGroup(3600, "42 %")]);
  }
});
