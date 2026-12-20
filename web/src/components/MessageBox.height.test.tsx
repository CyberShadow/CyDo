// @vitest-environment jsdom
import { createRef, type ComponentChildren } from "preact";
import { useMemo, useRef } from "preact/hooks";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { DevModeContext } from "../devMode";
import type { DisplayMessage } from "../types";
import { estimateHeight, type HeightModel } from "../messageHeight";
import {
  MessageListHeightContext,
  MessageRowContext,
  useListWidth,
} from "../messageHeightCache";
import {
  RowActivationContext,
  useRowActivation,
} from "../messageRowActivation";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { actStep, ownedRoots } from "../test-support/preactAct";
import { AssistantMessage } from "./AssistantMessage";
import { toolViews } from "./ToolCall";
import { MessageBox } from "./MessageBox";
import { MessageList } from "./MessageList";
import { withTaskLinks } from "../test-support/taskLinks";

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

let intersections: ReturnType<typeof stubIntersectionObserver>;
beforeAll(() => {
  vi.stubGlobal("ResizeObserver", TestResizeObserver);
  intersections = stubIntersectionObserver();
});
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
  const activation = useRowActivation(ref);
  const context = useMemo(
    () => (width === 0 ? null : { taskUuid, list, width }),
    [taskUuid, list, width],
  );
  return (
    <div ref={ref}>
      <MessageListHeightContext.Provider value={context}>
        <RowActivationContext.Provider value={activation}>
          <MessageRowContext.Provider value="row">
            {children}
          </MessageRowContext.Provider>
        </RowActivationContext.Provider>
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

function setNear(row: Element, near: boolean) {
  return actStep(() => {
    intersections.deliverByRootMargin("150% 0px", row, near);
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

it("keeps the estimate without an activation provider", async () => {
  const root = roots.create();
  const taskUuid = `task-${nextTask++}`;
  function draw(key: number) {
    roots.render(
      <List taskUuid={taskUuid}>
        <RowActivationContext.Provider value={null}>
          <MessageBox class="row" height={model} key={key} />
        </RowActivationContext.Provider>
      </List>,
      root,
    );
    return root.querySelector<HTMLDivElement>(".row")!;
  }
  const row = draw(0);
  await TestResizeObserver.instance.deliver(
    resize(root.firstElementChild!, wide),
  );
  expectHint(row, estimate(wide));
  expect(intersections.has(row)).toBe(false);
  expect(row.hasAttribute("data-forced")).toBe(false);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  expectHint(draw(1), estimate(wide));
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

it("records a near row and reuses its measured height on remount", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setNear(row, true);
  expect(row.hasAttribute("data-forced")).toBe(true);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(true);
  expectHint(row, estimate(wide));

  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  expectHint(row, estimate(wide));
  expectHint(render(1), measured);
});

it("records a row before its list entry at the new width and estimate", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setNear(row, true);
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
  await setNear(row, true);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));
  await TestResizeObserver.instance.deliver(
    resize(row, 0, 250),
    resize(list, 0),
  );
  expectHint(render(1), measured);
});

it("unobserves a row leaving the near margin and ignores a pending delivery", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setNear(row, true);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));

  await setNear(row, false);
  expect(row.hasAttribute("data-forced")).toBe(false);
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
  await setNear(row, true);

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
  await setNear(row, true);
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
  await setNear(row, true);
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
  await setNear(row, true);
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
  await setNear(row, true);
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

it("stops recording after summary activation, even after the row reenters the near margin", async () => {
  const { list, row, render } = mountList();
  await TestResizeObserver.instance.deliver(resize(list, wide));
  await setNear(row, true);
  await TestResizeObserver.instance.deliver(resize(row, wide, measured));

  const summary = row.querySelector("summary")!;
  await actStep(() => {
    summary.click();
  });
  expect(summary.parentElement!.hasAttribute("open")).toBe(true);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await setNear(row, false);
  await setNear(row, true);
  expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  await TestResizeObserver.instance.deliver(resize(row, wide, 250));
  expectHint(render(1), measured);
});

it.each(["content", "viewport"] as const)(
  "reports a visible scroll position clamped by a %s resize",
  async (resized) => {
    const root = roots.create();
    const reportScroll = vi.fn<(up: boolean) => void>();
    const containerRef = createRef<HTMLDivElement>();
    roots.render(
      withTaskLinks(
        <MessageList
          taskTid={1}
          taskUuid="resize-scroll"
          containerRef={containerRef}
          messages={[]}
          replacementEvents={new Map()}
          onScrollStateChange={reportScroll}
          isProcessing={false}
          bandStatus=""
        />,
      ),
      root,
    );

    const viewport = containerRef.current!;
    const content = viewport.querySelector(".message-list-inner")!;
    const observer = TestResizeObserver.instance;
    expect(reportScroll).toHaveBeenLastCalledWith(false);
    expect(observer.observed).toEqual(new Set([viewport, content]));

    viewport.scrollTop = -100;
    await actStep(() => {
      viewport.dispatchEvent(new Event("scroll"));
    });
    expect(reportScroll).toHaveBeenLastCalledWith(true);

    viewport.scrollTop = 0;
    await observer.deliver(
      resized === "content"
        ? resize(content, wide, 100)
        : resize(viewport, wide, 900),
    );
    expect(reportScroll).toHaveBeenLastCalledWith(false);
  },
);

it("leaves a click-expanded turn result without an inline size at an observed list width", async () => {
  const root = roots.create();
  const resultData = {
    subtype: "success",
    isError: false,
    numTurns: 1,
    durationMs: 0,
    result: "Turn result",
    usage: { input_tokens: 0, output_tokens: 0 },
  };
  roots.render(
    withTaskLinks(
      <MessageList
        taskTid={1}
        taskUuid="result-height"
        containerRef={createRef()}
        messages={[
          { id: "success", type: "result", content: [], resultData },
          {
            id: "failure",
            type: "result",
            content: [],
            resultData: {
              ...resultData,
              subtype: "error_during_execution",
              isError: true,
            },
          },
        ]}
        replacementEvents={new Map()}
        isProcessing={false}
        bandStatus=""
      />,
    ),
    root,
  );

  const list = root.querySelector(".message-list")!;
  expect(TestResizeObserver.instance.observed.has(list)).toBe(true);
  await TestResizeObserver.instance.deliver(resize(list, wide));
  expect(
    root.querySelector<HTMLElement>(".result-message.result-error")!.style
      .containIntrinsicSize,
  ).toMatch(/^auto [1-9]\d*px$/);

  expect(root.querySelector(".result-message.result-success")).toBeNull();
  const divider = root.querySelector<HTMLElement>(
    ".result-divider.result-success",
  )!;
  await actStep(() => {
    divider.click();
  });

  const opened = root.querySelector<HTMLElement>(
    ".result-message.result-success",
  )!;
  expect(opened.querySelector(".result-text")?.textContent).toBe("Turn result");
  expect(opened.style.containIntrinsicSize).toBe("");
});

it.each([
  "system",
  "parse_error headline",
  "parse_error details",
  "stderr",
  "result",
] as const)("sizes cold %s rows from their wrapped text", async (kind) => {
  const root = roots.create();
  const message = (id: string, text: string): DisplayMessage => {
    if (kind === "result") {
      return {
        id,
        type: "result",
        content: [],
        resultData: {
          subtype: "error_during_execution",
          isError: true,
          numTurns: 1,
          durationMs: 0,
          result: text,
          usage: { input_tokens: 0, output_tokens: 0 },
        },
      };
    }
    return {
      id,
      type: "system",
      subtype:
        kind === "stderr"
          ? "stderr"
          : kind === "system"
            ? undefined
            : "parse_error",
      content: [
        {
          type: "text",
          text:
            kind === "parse_error details"
              ? `Protocol parse error\n${text}`
              : text,
        },
      ],
    };
  };
  const wrapped = "0123456789".repeat(31);
  roots.render(
    <DevModeContext.Provider value={true}>
      {withTaskLinks(
        <MessageList
          taskTid={1}
          taskUuid={`cold-${kind}`}
          onScrollStateChange={vi.fn()}
          containerRef={createRef()}
          messages={[message("short", "one line"), message("wrapped", wrapped)]}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />,
      )}
    </DevModeContext.Provider>,
    root,
  );

  const list = root.querySelector(".message-list")!;
  function hint(id: string) {
    const row = root.querySelector<HTMLElement>(`#msg-${id} .message`)!;
    const hint = row.style.containIntrinsicSize;
    expect(hint).toMatch(/^auto [1-9]\d*px$/);
    return Number(hint.slice(5, -2));
  }

  await TestResizeObserver.instance.deliver(resize(list, wide));
  const wideHints = [hint("short"), hint("wrapped")];
  const wideGrowth = wideHints[1]! - wideHints[0]!;
  const content = list.querySelector(".message-list-inner")!;
  expect(TestResizeObserver.instance.observed.has(content)).toBe(true);
  await TestResizeObserver.instance.deliver(resize(content, narrow));
  expect([hint("short"), hint("wrapped")]).toEqual(wideHints);
  await TestResizeObserver.instance.deliver(resize(list, narrow));
  const narrowGrowth = hint("wrapped") - hint("short");

  // At 800px, three lines fit the long text. Result text uses 22.5px
  // lines, while the preformatted text uses 18px lines.
  expect(wideGrowth).toBe(kind === "result" ? 45 : 36);
  // At 400px, the monospace text takes seven lines.
  if (kind === "result") {
    expect(narrowGrowth).toBeGreaterThan(wideGrowth);
  } else {
    expect(narrowGrowth).toBe(108);
  }
});

it("gives standalone stderr the same cold hint for the same printed text", async () => {
  const root = roots.create();
  const plain = "warning ".repeat(120);
  const colored = "\x1b[38;2;120;150;225mwarning\x1b[0m ".repeat(120);
  const messages: DisplayMessage[] = [plain, colored].map((text, index) => ({
    id: `stderr-${index}`,
    type: "system",
    subtype: "stderr",
    content: [{ type: "text", text }],
  }));

  roots.render(
    <DevModeContext.Provider value={true}>
      {withTaskLinks(
        <MessageList
          taskTid={1}
          taskUuid="stderr-ansi-height"
          containerRef={createRef()}
          messages={messages}
          replacementEvents={new Map()}
          isProcessing={false}
          bandStatus=""
        />,
      )}
    </DevModeContext.Provider>,
    root,
  );

  const list = root.querySelector(".message-list")!;
  await TestResizeObserver.instance.deliver(resize(list, 368));
  const rows = [...root.querySelectorAll<HTMLElement>(".stderr-message")];
  expect(rows.map((row) => row.querySelector("pre")?.textContent)).toEqual([
    plain,
    plain,
  ]);
  const [plainHint, coloredHint] = rows.map(
    (row) => row.style.containIntrinsicSize,
  );
  expect(plainHint).toMatch(/^auto [1-9]\d*px$/);
  expect(coloredHint).toBe(plainHint);
});

function UnregisteredToolBody() {
  return <div>Unregistered tool body</div>;
}

function mountAssistantWithUnregisteredTool() {
  const block = {
    type: "tool_use",
    itemId: "tool",
    creationOrder: 1,
    completed: true,
    text: "",
    name: "HeightFallback",
    driver: "claude",
    input: {},
  } as const;
  const content = [
    {
      type: "text" as const,
      itemId: "text",
      creationOrder: 0,
      completed: true,
      text: "Assistant text",
    },
    block,
  ];
  const root = roots.create();
  const views = toolViews as Record<string, (typeof toolViews)[string]>;
  views["claude/HeightFallback"] = {
    input: () => ({ body: <UnregisteredToolBody /> }),
    result: "confirmation",
  };
  try {
    roots.render(
      <List taskUuid="unregistered-height-tool">
        {withTaskLinks(
          <AssistantMessage
            message={{ id: "assistant", type: "assistant", content }}
            resolvedBlocks={content}
          />,
        )}
      </List>,
      root,
    );
    return root;
  } finally {
    delete views["claude/HeightFallback"];
  }
}

it("uses the CSS fallback and skips observation for an unregistered tool body in production", async () => {
  vi.stubEnv("MODE", "production");
  try {
    const root = mountAssistantWithUnregisteredTool();
    const list = root.firstElementChild!;
    const row = root.querySelector<HTMLElement>(".message")!;
    expect(row.textContent).toContain("Unregistered tool body");
    expect(TestResizeObserver.instance.observed.has(list)).toBe(true);
    await TestResizeObserver.instance.deliver(resize(list, wide));
    expect(row.style.containIntrinsicSize).toBe("");
    await setNear(row, true);
    expect(TestResizeObserver.instance.observed.has(row)).toBe(false);
  } finally {
    vi.unstubAllEnvs();
  }
});

it("names an unregistered tool body when estimating in test mode", () => {
  expect(mountAssistantWithUnregisteredTool).toThrow(
    "no height model for <UnregisteredToolBody>",
  );
});
