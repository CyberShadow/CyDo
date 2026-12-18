// @vitest-environment jsdom
import { render as renderToString } from "preact-render-to-string";
import { expect, it } from "vitest";
import {
  estimateHeight,
  markdownSegments,
  messageInset,
  proseStyle,
} from "../messageHeight";
import { withTaskLinks } from "../test-support/taskLinks";
import { Markdown } from "./Markdown";

function markup(text: string, documentMode = false): HTMLDivElement {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    withTaskLinks(
      <Markdown
        text={text}
        documentMode={documentMode}
        enableSourceToggle={false}
      />,
    ),
  );
  return root;
}

function height(text: string, documentMode = false, width = 648): number {
  const segments = markdownSegments(
    text,
    proseStyle,
    documentMode ? "document" : "chat",
  );
  return estimateHeight({ inset: messageInset, segments }, width);
}

it.each([
  { documentMode: false, breaks: 2 },
  { documentMode: true, breaks: 0 },
])(
  "sizes soft breaks with documentMode=$documentMode",
  ({ documentMode, breaks }) => {
    const source = "First line\nSecond line\nThird line";
    const renderedBreaks = markup(source, documentMode).querySelectorAll(
      "br",
    ).length;
    expect(renderedBreaks).toBe(breaks);
    expect(height(source, documentMode) / proseStyle.lineHeight).toBe(
      1 + renderedBreaks,
    );
  },
);

it("adds cell padding and a collapsed border for each rendered table row", () => {
  const table = (count: number) =>
    [
      "| Check | Result |",
      "| --- | --- |",
      ...Array<string>(count).fill("| Build | Pass |"),
    ].join("\n");
  const short = table(1);
  const long = table(40);
  expect(markup(short).querySelectorAll("tr")).toHaveLength(2);
  expect(markup(long).querySelectorAll("tr")).toHaveLength(41);
  expect(height(long) - height(short)).toBe(39 * (proseStyle.lineHeight + 13));
});

it.each([false, true])(
  "sizes a table row by its tallest cell with documentMode=%s",
  (documentMode) => {
    const table = (row: string) => `| Check | Result |\n| --- | --- |\n${row}`;
    const singleLine = table("| Build Test Ship | Pass Done |");
    const multiline = table("| Build<br>Test<br>Ship | Pass<br>Done |");
    const cells = Array.from(
      markup(multiline, documentMode).querySelectorAll("tbody td"),
    );
    const breaks = cells.map((cell) => cell.querySelectorAll("br").length);
    expect(breaks).toEqual(documentMode ? [2, 1] : [0, 0]);
    if (!documentMode) {
      expect(cells.map((cell) => cell.textContent)).toEqual([
        "Build<br>Test<br>Ship",
        "Pass<br>Done",
      ]);
    }
    expect(
      height(multiline, documentMode) - height(singleLine, documentMode),
    ).toBe(Math.max(...breaks) * proseStyle.lineHeight);
  },
);

it("counts a document table break alongside literal break spellings", () => {
  const table = (separator: string) =>
    [
      "| Check |",
      "| --- |",
      `| Build${separator}Test \`<br>\` \\<br> [logs](https://example.com/logs "<br>") |`,
    ].join("\n");
  const singleLine = table(" ");
  const multiline = table("<br>");
  const cell = markup(multiline, true).querySelector("tbody td");
  expect(cell?.querySelectorAll("br")).toHaveLength(1);
  expect(cell?.querySelector("code")?.textContent).toBe("<br>");
  expect(cell?.textContent).toBe("BuildTest <br> <br> logs");
  expect(cell?.querySelector("a")?.textContent).toBe("logs");
  expect(height(singleLine, true)).toBe(
    height("| Check |\n| --- |\n| Build Test logs |", true),
  );
  expect(height(multiline, true) - height(singleLine, true)).toBe(
    proseStyle.lineHeight,
  );
});

it("adds the collapsed margin between successive Markdown list items", () => {
  const list = (count: number) =>
    Array<string>(count).fill("- Review").join("\n");
  const short = list(1);
  const long = list(9);
  expect(markup(short).querySelectorAll("li")).toHaveLength(1);
  expect(markup(long).querySelectorAll("li")).toHaveLength(9);
  // List items have a 0.25em margin and the prose font is 15px.
  expect(height(long) - height(short)).toBe(8 * (proseStyle.lineHeight + 3.75));
});

it("wraps quoted lines in the space left by the quote padding and border", () => {
  const line = "word ".repeat(9).trimEnd();
  const plain = [line, line].join("\n");
  const quoted = [`> ${line}`, `> ${line}`].join("\n");
  expect(markup(quoted).querySelectorAll("blockquote br")).toHaveLength(1);
  expect(height(quoted) - height(plain)).toBe(0);
  expect(height(quoted, false, 368) - height(plain, false, 368)).toBe(
    2 * proseStyle.lineHeight,
  );
});

it("sizes a 20-item link index independently of destination length", () => {
  const links = (destination: string) =>
    Array.from(
      { length: 20 },
      (_, i) => `- [Linux build artifact ${i + 1}](${destination}/${i + 1})`,
    ).join("\n");
  const short = links("https://github.com");
  const long = links(
    "https://github.com/example/build-artifact-index/actions/runs/23049876012/artifacts",
  );
  const shortMarkup = markup(short);
  const longMarkup = markup(long);
  expect(longMarkup.querySelectorAll("li a")).toHaveLength(20);
  expect(longMarkup.textContent).toBe(shortMarkup.textContent);
  expect(height(long)).toBe(height(short));
});

// Force small differences in visible character count to affect wrapping.
const narrowWidth = messageInset + 7.31;

it.each([false, true])(
  "allows more wrapping for inline code paths with documentMode=%s",
  (documentMode) => {
    const paths = [
      "web/src/components/Markdown.height.test.tsx",
      "web/src/components/MdastRenderer.tsx",
      "web/src/lib/markdownInlineWidth.ts",
    ];
    const list = (format: (path: string) => string) =>
      paths
        .map(
          (path) =>
            `- Review the wrapping behavior in ${format(path)} before shipping.`,
        )
        .join("\n");
    const prose = list((path) => path);
    const code = list((path) => `\`${path}\``);
    const renderedProse = markup(prose, documentMode);
    const renderedCode = markup(code, documentMode);
    expect(renderedProse.querySelectorAll("code")).toHaveLength(0);
    expect(
      Array.from(
        renderedCode.querySelectorAll("li code"),
        (span) => span.textContent,
      ),
    ).toEqual(paths);
    expect(renderedCode.textContent).toBe(renderedProse.textContent);
    expect(height(code, documentMode, 700)).toBeGreaterThan(
      height(prose, documentMode, 700),
    );
  },
);

it("sizes equivalent inline code spans independently of their delimiters", () => {
  const single = "`build status`";
  const double = "`` build status ``";
  for (const source of [single, double]) {
    expect(markup(source).querySelector("code")?.textContent).toBe(
      "build status",
    );
  }
  expect(height(double, false, narrowWidth)).toBe(
    height(single, false, narrowWidth),
  );
});

it("allows more wrapping for document keyboard markup", () => {
  const prose = "Press Escape to close the preview.";
  const keyboard = "Press <kbd>Escape</kbd> to close the preview.";
  const rendered = markup(keyboard, true);
  expect(rendered.querySelector("kbd")?.textContent).toBe("Escape");
  expect(rendered.textContent).toBe(markup(prose, true).textContent);
  expect(height(keyboard, true, narrowWidth)).toBeGreaterThan(
    height(prose, true, narrowWidth),
  );
});

it.each([
  {
    feature: "link destination and title",
    source: '[Build status](https://example.com/build(v2) "Latest build")',
    display: "Build status",
  },
  {
    feature: "resolved reference and definition",
    source: '[Build status][report]\n\n[report]: https://example.com "Report"',
    display: "Build status",
  },
  {
    feature: "unresolved reference",
    source: "[Build status][missing]",
    display: "[Build status][missing]",
  },
  {
    feature: "paired emphasis and strong delimiters",
    source: "*Build* **status**",
    display: "Build status",
  },
  {
    feature: "punctuation escapes",
    source: String.raw`Build \[status\] \!`,
    display: "Build [status] !",
  },
  {
    feature: "unmatched markers",
    source: "Build *status and `logs",
    display: "Build *status and `logs",
  },
])("sizes $feature using the displayed text", ({ source, display }) => {
  expect(markup(source).textContent).toBe(display);
  expect(height(source, false, narrowWidth)).toBe(
    Math.ceil(
      (display.length * proseStyle.charWidth) / (narrowWidth - messageInset),
    ) * proseStyle.lineHeight,
  );
});

it("sizes image alt text independently of destination and title", () => {
  const short = "![Build status](https://example.com/status.png)";
  const long =
    '![Build status](https://example.com/build(v2)/status.png "Latest build")';
  expect(markup(short).querySelector("img")?.alt).toBe("Build status");
  expect(markup(long).querySelector("img")?.alt).toBe("Build status");
  expect(height(long, false, narrowWidth)).toBe(
    height(short, false, narrowWidth),
  );
});

it("keeps the URL text of angle and bare autolinks", () => {
  const url = "https://example.com/actions/artifacts";
  for (const source of [url, `<${url}>`]) {
    expect(markup(source).querySelector("a")?.textContent).toBe(url);
    expect(height(source, false, narrowWidth)).toBe(
      url.length * proseStyle.lineHeight,
    );
  }
});

it("sizes inline HTML tags as literal text in chat and strips them in documents", () => {
  const source = "Build <span>status</span>";
  expect(markup(source).textContent).toBe(source);
  expect(markup(source, true).textContent).toBe("Build status");
  expect(height(source, false, narrowWidth)).toBe(
    height("Build status", false, narrowWidth) +
      (source.length - "Build status".length) * proseStyle.lineHeight,
  );
  expect(height(source, true, narrowWidth)).toBe(
    height("Build status", true, narrowWidth),
  );
});

it.each([" open", ' open="false"'])(
  "sizes a document disclosure body only when opened with %s",
  (openAttribute) => {
    const summary = "Validation matrix";
    const table = [
      "| Check | Result |",
      "| --- | --- |",
      ...Array<string>(22).fill("| Build | Pass |"),
    ].join("\n");
    const disclosure = (attributes: string) =>
      `<details${attributes}>\n<summary>${summary}</summary>\n\n${table}\n\n</details>`;
    const closed = disclosure(' title="open"');
    const open = disclosure(openAttribute);

    for (const [source, isOpen] of [
      [closed, false],
      [open, true],
    ] as const) {
      const details = markup(source, true).querySelector("details");
      expect(details?.open).toBe(isOpen);
      expect(details?.querySelector("summary")?.textContent).toBe(summary);
      expect(details?.querySelectorAll("tr")).toHaveLength(23);
    }

    const closedHeight = height(closed, true);
    const summaryHeight = height(summary, true);
    expect(closedHeight).toBeGreaterThanOrEqual(summaryHeight);
    expect(closedHeight).toBeLessThan(summaryHeight + proseStyle.lineHeight);
    expect(height(open, true) - height(closed, true)).toBeGreaterThanOrEqual(
      height(table, true),
    );
    expect(markup(closed).textContent).toContain('<details title="open">');
    expect(height(closed)).toBeGreaterThan(height(closed, true));
  },
);

it("sizes a Mermaid top-down chain by its depth and a text fence by source lines", () => {
  const shortChain = "Start --> Finish";
  const longChain = Array.from({ length: 16 }, (_, i) => `Step${i + 1}`).join(
    " --> ",
  );
  const fence = (language: string, chain: string) =>
    `\`\`\`${language}\nflowchart TD\n${chain}\n\`\`\``;
  const plain = fence("text", longChain);
  expect(markup(plain).querySelector("pre code")?.textContent.trim()).toBe(
    `flowchart TD\n${longChain}`,
  );
  expect(height(plain)).toBe(height(fence("text", shortChain)));
  expect(height(plain)).toBe(2 * 22.5 + 24);
  expect(height(fence("mermaid", longChain))).toBeGreaterThan(
    height(fence("mermaid", shortChain)) + 400,
  );
});
