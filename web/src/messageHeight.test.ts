import { describe, expect, it } from "vitest";
import {
  blockSegments,
  estimateHeight,
  markdownSegments,
  messageInset,
  monoSegment,
  plainSegments,
  proseStyle,
  toolHeaderHeight,
  toolMonoStyle,
  toolResultCap,
  toolResultHeaderHeight,
  userTextStyle,
  type Segment,
} from "./messageHeight";
import type { Block } from "./types";

function height(
  segments: readonly Segment[],
  width = 648,
  viewportHeight?: number,
) {
  return estimateHeight(
    { inset: messageInset, segments },
    width,
    viewportHeight,
  );
}

describe("message height estimates", () => {
  const longLine = "word ".repeat(120).trimEnd();

  it.each([
    [
      "fenced code",
      markdownSegments("```ts\n" + longLine + "\n```", proseStyle, "document"),
    ],
    ["monospace output", [monoSegment(longLine, toolMonoStyle)]],
  ] as const)("keeps %s height independent of width", (_, segments) => {
    expect(height(segments, 400)).toBe(height(segments, 1_000));
  });

  it.each([
    [
      "Markdown prose",
      markdownSegments(longLine, proseStyle, "chat"),
      proseStyle,
    ],
    ["plain text", plainSegments(longLine, userTextStyle), userTextStyle],
  ] as const)("wraps %s to the available width", (_, segments, style) => {
    const available = 400 - messageInset - style.inset;
    const lines = Math.ceil((longLine.length * style.charWidth) / available);
    expect(height(segments, 400)).toBe(Math.round(lines * style.lineHeight));
    expect(height(segments, 400)).toBeGreaterThan(height(segments, 1_000));
  });

  it("joins soft line breaks into one wrapped paragraph", () => {
    const lines = ["A short line of source", "followed by another one."];
    for (const width of [400, 1_000]) {
      expect(
        height(
          markdownSegments(lines.join("\n"), proseStyle, "document"),
          width,
        ),
      ).toBe(
        height(
          markdownSegments(lines.join(" "), proseStyle, "document"),
          width,
        ),
      );
    }
    expect(height(plainSegments(lines.join("\n"), userTextStyle))).toBe(
      Math.round(2 * userTextStyle.lineHeight),
    );
  });

  it.each(["two spaces  \nnext", "backslash\\\nnext", "# heading\nnext"])(
    "preserves Markdown line boundaries in %j",
    (text) => {
      expect(height(markdownSegments(text, proseStyle, "document"))).toBe(
        2 * proseStyle.lineHeight,
      );
    },
  );

  it("joins a soft break inside a document blockquote", () => {
    expect(
      height(markdownSegments("> first\n> second", proseStyle, "document")),
    ).toBe(proseStyle.lineHeight);
  });

  it("does not truncate a capped paragraph at its soft breaks", () => {
    const lines = Array<string>(200).fill("a short line of text");
    const estimate = (text: string) =>
      height(markdownSegments(text, proseStyle, "document", 340), 1000);
    expect(estimate(lines.join("\n"))).toBe(estimate(lines.join(" ")));
  });

  it("adds the paragraph gap for a blank Markdown line", () => {
    expect(
      height(markdownSegments("First\n\nSecond", proseStyle, "document")),
    ).toBe(Math.round(2 * proseStyle.lineHeight + proseStyle.blankLine));
  });

  it("counts empty lines inside fences as code and omits the delimiters", () => {
    const fenced = (code: string) =>
      markdownSegments(`~~~ts\n${code}\n~~~`, proseStyle, "document");
    expect(height(fenced("one"))).toBe(47);
    expect(height(fenced("one\n\nthree"))).toBe(92);
  });

  it("caps a 2,000-line tool result and adds its chrome", () => {
    const chrome = 12;
    const style = { ...toolMonoStyle, chrome, cap: toolResultCap };
    expect(
      height([monoSegment("output\n".repeat(1_999) + "last", style)]),
    ).toBe(toolResultCap + chrome);
  });

  it("caps nested content at half the supplied viewport height", () => {
    const segments: Segment[] = [
      {
        kind: "capped",
        model: { inset: 0, segments: [{ kind: "fixed", px: 360 }] },
        chrome: 12,
        cap: "half-viewport",
      },
    ];
    expect(height(segments, 648, 500)).toBe(262);
    expect(height(segments, 648, 800)).toBe(372);
  });

  it("reuses unchanged block models when a streaming block is replaced", () => {
    const settled: Block = {
      type: "text",
      itemId: "settled",
      text: "First block",
      completed: true,
      creationOrder: 0,
    };
    const streaming: Block = {
      ...settled,
      itemId: "streaming",
      text: "Partial",
      completed: false,
      creationOrder: 1,
    };
    const model = (block: Block) => blockSegments(block, () => [])!;
    const settledModel = model(settled);
    const partialModel = model(streaming);
    expect(model(streaming)).toBe(partialModel);

    const updatedModel = model({ ...streaming, text: longLine });
    expect(updatedModel).not.toBe(partialModel);
    expect(height(updatedModel)).toBeGreaterThan(height(partialModel));
    expect(model(settled)).toBe(settledModel);
  });
});

// Match rows from task 67791's web/spike/page.tsx. The measured content-box
// heights come from firefox.json, accuracy at list width 648px.
const sentences = [
  "I traced the write through the session store and found that the handler keeps the old epoch until the next acknowledgement.",
  "The integration test drives the normal entry point and checks the resulting row after the server flushes the update.",
  "There are two callers. The history replay path has the original request, while the live path receives the normalized data.",
  "The timing difference comes from the child process closing stdout before its final status reaches the subscriber.",
  "I moved the conversion next to the protocol declaration so the two callers share the same ordering and defaults.",
  "The narrow viewport also exposes a wrapping issue when a generated filename appears next to the extra status chip.",
  "I will rerun the focused checks and compare the results with the clean checkout to identify the remaining discrepancy.",
];
const paragraph = (seed: number, count: number) =>
  Array.from(
    { length: count },
    (_, index) => sentences[(seed + index) % sentences.length],
  ).join(" ");
const code = Array.from(
  { length: 18 },
  (_, index) =>
    `  expect(state.task(${10 + index}).entries.find((entry) => entry.pending)?.revision).toEqual(${2 * index});`,
).join("\n");

it.each([
  {
    row: "prose (a5)",
    measured: 216, // actual[8]
    segments: markdownSegments(paragraph(5, 6), proseStyle, "chat"),
  },
  {
    row: "fenced code (a10)",
    measured: 639, // actual[16]
    segments: markdownSegments(
      `${paragraph(10, 2)}\n\n\`\`\`typescript\n${code}\n\`\`\`\n\n${paragraph(11, 3)}`,
      proseStyle,
      "chat",
    ),
  },
  {
    row: "collapsed Read tools (a2)",
    measured: 244, // actual[4]
    segments: [
      // C2 receives fixed header segments for the two collapsed Read calls.
      { kind: "fixed", px: toolHeaderHeight + toolResultHeaderHeight },
      { kind: "fixed", px: toolHeaderHeight + toolResultHeaderHeight },
      ...markdownSegments(paragraph(2, 3), proseStyle, "chat"),
    ] satisfies Segment[],
  },
])(
  "estimates $row within the Firefox accuracy band",
  ({ segments, measured }) => {
    const ratio = height(segments) / measured;
    expect(ratio).toBeGreaterThanOrEqual(0.7);
    expect(ratio).toBeLessThanOrEqual(1.5);
  },
);
