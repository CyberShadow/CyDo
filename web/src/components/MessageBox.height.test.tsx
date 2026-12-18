// @vitest-environment jsdom
import type { ComponentChildren } from "preact";
import { useMemo, useRef } from "preact/hooks";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { estimateHeight, type HeightModel } from "../messageHeight";
import {
  MessageListHeightContext,
  MessageRowContext,
  useListWidth,
} from "../messageHeightCache";
import { actStep, ownedRoots } from "../test-support/preactAct";
import { MessageBox } from "./MessageBox";

const roots = ownedRoots();
const wide = 800;
const narrow = 400;
const measured = 173;
const model: HeightModel = {
  inset: 32,
  segments: [
    {
      kind: "wrapped",
      lines: [150],
      lineHeight: 24,
      charWidth: 7,
      inset: 0,
      blankLine: 8,
    },
  ],
};

class TestResizeObserver implements ResizeObserver {
  static instance: TestResizeObserver;
  readonly observed = new Set<Element>();

  constructor(private readonly callback: ResizeObserverCallback) {
    TestResizeObserver.instance = this;
  }

  observe(target: Element) {
    this.observed.add(target);
  }

  unobserve(target: Element) {
    this.observed.delete(target);
  }

  disconnect() {
    this.observed.clear();
  }

  deliver(...entries: ResizeObserverEntry[]) {
    return actStep(() => {
      this.callback(entries, this);
    });
  }
}

beforeAll(() => vi.stubGlobal("ResizeObserver", TestResizeObserver));
afterAll(() => vi.unstubAllGlobals());

function resize(target: Element, inlineSize: number, blockSize = 0) {
  const size = [{ inlineSize, blockSize }];
  return {
    target,
    contentBoxSize: size,
    borderBoxSize: size,
    devicePixelContentBoxSize: size,
    contentRect: new DOMRect(0, 0, inlineSize, blockSize),
  };
}

function List({
  taskUuid,
  children,
}: {
  taskUuid: string;
  children: ComponentChildren;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const { list, width } = useListWidth(ref);
  const context = useMemo(
    () => (width === 0 ? null : { taskUuid, list, width }),
    [taskUuid, list, width],
  );
  return (
    <div ref={ref}>
      <MessageListHeightContext.Provider value={context}>
        <MessageRowContext.Provider value="row">
          {children}
        </MessageRowContext.Provider>
      </MessageListHeightContext.Provider>
    </div>
  );
}

let nextTask = 0;
function mountList(height: HeightModel | null = model, defaultOpen = false) {
  const root = roots.create();
  const taskUuid = `task-${nextTask++}`;
  function render(key: number) {
    roots.render(
      <List taskUuid={taskUuid}>
        <MessageBox class="row" height={height ?? undefined} key={key}>
          <details
            open={defaultOpen}
            data-message-default-open={defaultOpen ? "" : undefined}
          >
            <summary>Details</summary>
          </details>
          <MessageBox class="nested" height={model} />
        </MessageBox>
      </List>,
      root,
    );
    return root.querySelector<HTMLDivElement>(".row")!;
  }
  const row = render(0);
  return { list: root.firstElementChild!, row, render };
}

function setSkipped(row: Element, skipped: boolean) {
  return actStep(() => {
    row.dispatchEvent(
      Object.assign(new Event("contentvisibilityautostatechange"), { skipped }),
    );
  });
}

function expectHint(row: HTMLDivElement, height: number) {
  expect(row.style.containIntrinsicSize).toBe(`auto ${height}px`);
}

function estimate(width: number) {
  return estimateHeight(model, width, window.innerHeight);
}

it("leaves a modeled box with no contexts to the CSS fallback", () => {
  const root = roots.create();
  roots.render(<MessageBox class="row" height={model} />, root);
  expect(root.querySelector(".row")!.getAttribute("style")).toBeNull();
});

it("leaves a box with no height model to the CSS fallback", async () => {
  const { list, row } = mountList(null);
  await TestResizeObserver.instance.deliver(resize(list, wide));
  expect(row.getAttribute("style")).toBeNull();
});

it("keeps a nested box out of its parent's height context", async () => {
  const { list, row } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));

  expectHint(row, estimate(wide));
  expect(row.querySelector(".nested")!.getAttribute("style")).toBeNull();
});

it("uses the estimate until remount after a measurement", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(true);
  expectHint(row, estimate(wide));

  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  expectHint(row, estimate(wide));
  expectHint(render(1), measured);
});

it("records a row before its list entry at the new width and estimate", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  expect(estimate(wide)).not.toBe(estimate(narrow));

  await TestResizeObserver.instance.deliver(
    resize(row, narrow, measured),
    resize(list, narrow),
  );
  expectHint(render(1), measured);

  await TestResizeObserver.instance.deliver(resize(list, wide));
  expectHint(render(2), estimate(wide));
});

it("keeps the previous width and measurement when the list is hidden", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, 0));
  expect(row.getAttribute("style")).toBeNull();

  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  await TestResizeObserver.instance.deliver(
    resize(row, 0, 250),
    resize(list, 0),
  );
  expectHint(render(1), measured);
});

it("unobserves a skipped row and ignores a pending delivery", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));

  await setSkipped(row, true);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await TestResizeObserver.instance.deliver(resize(row, wide, 250));
  expectHint(render(1), measured);
});

it("rejects a taller measurement after restoring the viewport at the same width", async () => {
  const viewport = window.innerHeight;
  const capped: HeightModel = {
    inset: 0,
    segments: [
      {
        kind: "capped",
        cap: "half-viewport",
        chrome: 0,
        model: { inset: 0, segments: [{ kind: "fixed", px: viewport * 2 }] },
      },
    ],
  };
  const { list, row, render } = mountList(capped);
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);

  try {
    window.innerHeight = viewport + 200;
    await TestResizeObserver.instance.deliver(resize(row, wide, 627));
    expectHint(render(1), 627);
    window.innerHeight = viewport;
    expectHint(render(2), viewport / 2);
  } finally {
    window.innerHeight = viewport;
  }
});

it("keys viewport-capped rows even when their estimates collide", async () => {
  const viewport = window.innerHeight;
  const partialAllowance = 118;
  const capped: HeightModel = {
    inset: 0,
    segments: [
      {
        kind: "capped",
        cap: "half-viewport",
        chrome: 0,
        model: {
          inset: 0,
          segments: [{ kind: "fixed", px: partialAllowance }],
        },
      },
    ],
  };
  const { list, row, render } = mountList(capped);
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, 427));
  try {
    window.innerHeight = viewport + 400;
    await TestResizeObserver.instance.deliver(resize(row, wide, 627));
    expectHint(render(1), 627);
    window.innerHeight = viewport;
    expectHint(render(2), 427);
  } finally {
    window.innerHeight = viewport;
  }
});

it("reuses width-only heights across viewport height changes", async () => {
  const viewport = window.innerHeight;
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  try {
    window.innerHeight = viewport + 100;
    expectHint(render(1), measured);
  } finally {
    window.innerHeight = viewport;
  }
});

it("keeps measuring an initially open disclosure", async () => {
  const { list, row, render } = mountList(model, true);
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await actStep(() => {
    row.querySelector("details")!.dispatchEvent(new Event("toggle"));
  });
  expect(TestResizeObserver.instance.observed.has(row)).toBe(true);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  expectHint(render(1), measured);
});

it("preserves the default height when a disclosure opens without a click", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));

  const details = row.querySelector("details")!;
  await actStep(() => {
    details.open = true;
    details.dispatchEvent(new Event("toggle"));
  });
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured + 200));
  const remount = render(1);
  expect(remount.querySelector("details")!.open).toBe(false);
  expectHint(remount, measured);
});

it("stops recording after summary activation, even after another unskip", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setSkipped(row, false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));

  const summary = row.querySelector("summary")!;
  await actStep(() => {
    summary.click();
  });
  expect(summary.parentElement!.hasAttribute("open")).toBe(true);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await setSkipped(row, true);
  await setSkipped(row, false);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await TestResizeObserver.instance.deliver(resize(row, wide, 250));
  expectHint(render(1), measured);
});
