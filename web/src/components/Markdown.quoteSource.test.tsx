// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { HighlightGateContext } from "../highlight";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

// Source cases from the Chromium quote-selection spike.
const corpus = {
  prose:
    "Use *caution*, __strong wording__, and `` code`sample ``. Escape \\*literal\\* and \\[brackets\\].",
  heading: "Deployment Notes\n================",
  lists:
    "3) Build package\n   + Run tests\n     * Check coverage\n   + Review output\n8) Publish package",
  blockquote:
    "> Keep *this* wording.\n> And this line.\n>\n> A second paragraph.",
  code: "~~~typescript runnable\nconst answer = 42;\n\n~~~",
  highlightedCode: "```typescript\nconst answer = 42;\n```",
  table: "| Path | Status |\n| :--- | ---: |\n| src\\|test | **Ready** |",
  links:
    "Read [the spec](<https://example.com/spec> 'Release spec') and <https://example.org>.",
  tasks: 'See [42](/task/42) and [follow-up](/task/42 "work item").',
  local:
    'Review [log.txt](./log.txt "Run output").\nThen see ![plot](./plot.png "Chart").\nMove on.',
  localOneLine:
    'Review [log.txt](./log.txt "Run output") and ![plot](./plot.png "Chart").',
  nested:
    "> See [follow-up](/task/42).\n>\n> ~~~js\n> const inside = true;\n> ~~~",
  mixed: "Before.\n\n---\n\n![](/repo/plot.png)\n\nAfter.",
  mermaid: "```mermaid\nflowchart TD\n  A[Build] --> B[Test]\n```",
  mermaidSvg:
    "```mermaid\n---\nconfig:\n  htmlLabels: false\n---\nflowchart TD\n  A[Assemble] --> B[Verify]\n```",
  entities:
    "Use &amp; and &#x2603;, plus a soft\nbreak and hard  \nbreak and hard\\\nbreak.",
  whole: "Intro with *marks*.\n\n## Checks\n\n- first\n- second\n\nFinish.",
  crlf: "First.\r\n\r\n## Checks\r\n\r\nLast.",
  gaps: "Intro.\n\n\n## Next\n\n\n\nFinish.",
};
const streamParts = [
  "First message block.\n\n",
  "## Streaming heading\n\n",
  "See [42](/task/42).",
];

const expected: Record<keyof typeof corpus, string[]> = {
  prose: [corpus.prose],
  heading: [corpus.heading],
  lists: [corpus.lists],
  blockquote: [corpus.blockquote],
  code: [corpus.code],
  highlightedCode: [corpus.highlightedCode],
  table: [corpus.table],
  links: [corpus.links],
  tasks: [corpus.tasks],
  local: [corpus.local],
  localOneLine: [corpus.localOneLine],
  nested: [corpus.nested],
  mixed: ["Before.", "---", "![](/repo/plot.png)", "After."],
  mermaid: [corpus.mermaid],
  mermaidSvg: [corpus.mermaidSvg],
  entities: [corpus.entities],
  whole: ["Intro with *marks*.", "## Checks", "- first\n- second", "Finish."],
  crlf: ["First.", "## Checks", "Last."],
  gaps: ["Intro.", "## Next", "Finish."],
};

function show(root: HTMLDivElement, text: string) {
  return act(() => {
    roots.render(
      withTaskLinks(
        <HighlightGateContext.Provider value={false}>
          <Markdown text={text} enableSourceToggle={false} />
        </HighlightGateContext.Provider>,
      ),
      root,
    );
  });
}

function annotations(root: ParentNode) {
  return Array.from(
    root.querySelectorAll(".markdown > [data-markdown]"),
    (element) => element.getAttribute("data-markdown"),
  );
}

it.each(Object.keys(corpus) as (keyof typeof corpus)[])(
  "preserves top-level source for %s",
  async (name) => {
    const root = roots.create();
    await show(root, corpus[name]);
    expect(annotations(root)).toEqual(expected[name]);
  },
);

it("leaves list items and nested blocks unannotated", async () => {
  const root = roots.create();
  await show(
    root,
    [corpus.lists, corpus.blockquote, corpus.nested].join("\n\n"),
  );
  expect(root.querySelector(".markdown li")).not.toBeNull();
  expect(root.querySelector(".markdown blockquote p")).not.toBeNull();
  expect(root.querySelector(".markdown blockquote pre")).not.toBeNull();
  expect(
    root.querySelector(
      ".markdown li[data-markdown], .markdown li [data-markdown], .markdown blockquote p[data-markdown], .markdown blockquote .code-pre-wrap[data-markdown]",
    ),
  ).toBeNull();
});

it.each([
  [
    "indented list",
    "\n\n  - item\n    - nested\n\nTail",
    ["  - item\n    - nested", "Tail"],
  ],
  [
    "indented code",
    "    code line\n    more\n\nAfter.",
    ["    code line\n    more", "After."],
  ],
  [
    "nonbreaking space line",
    "First\n\u00a0\n\nLast",
    ["First\n\u00a0", "Last"],
  ],
  ["unclosed fence", "~~~\nabc\n   ", ["~~~\nabc"]],
  ["trailing spaces", "First  \n\nTail", ["First  ", "Tail"]],
  [
    "raw HTML",
    "<div>raw HTML</div>\n\nAfter.",
    ["<div>raw HTML</div>", "After."],
  ],
] as const)("keeps original source for %s", async (_name, text, sources) => {
  const root = roots.create();
  await show(root, text);
  expect(annotations(root)).toEqual(sources);
});

const streamedCases = [
  { name: "whole", text: corpus.whole, sources: expected.whole },
  { name: "gaps", text: corpus.gaps, sources: expected.gaps },
  { name: "mixed", text: corpus.mixed, sources: expected.mixed },
  {
    name: "fence with body and separator blank lines",
    text: corpus.code + "\n\n\nTail.",
    sources: [corpus.code, "Tail."],
  },
  {
    name: "stream parts",
    text: streamParts.join(""),
    sources: streamParts.map((part) => part.trimEnd()),
  },
];

it.each(streamedCases)(
  "preserves identical source when streaming $name",
  async ({ text, sources }) => {
    const whole = roots.create();
    await show(whole, text);
    expect(annotations(whole)).toEqual(sources);

    for (const chunks of [
      Array.from(text),
      text.match(/[^\n]*\n|[^\n]+$/g)!,
      text.match(/[\s\S]{1,3}/g)!,
    ]) {
      const root = roots.create();
      let streamed = "";
      for (const chunk of chunks) {
        streamed += chunk;
        await show(root, streamed);
      }
      expect(annotations(root)).toEqual(annotations(whole));
    }
  },
);

it("converts rendered blocks selected between text endpoints into only their source", async () => {
  const root = roots.create();
  await show(root, corpus.whole + "\n\n" + corpus.code);
  const markdown = root.querySelector(".markdown")!;
  const walker = document.createTreeWalker(markdown, NodeFilter.SHOW_TEXT);
  const first = walker.nextNode() as Text;
  let last = first;
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    last = node as Text;
  }
  expect(markdown.querySelector("button.btn-copy")).not.toBeNull();

  const range = document.createRange();
  range.setStart(first, 0);
  range.setEnd(last, last.length);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);

  expect(
    Array.from(fragment.childNodes, (node) => [
      node.nodeName,
      node.textContent,
    ]),
  ).toEqual([...expected.whole, corpus.code].map((source) => ["P", source]));
});

it.each([false, true])(
  "quotes a whole task list selected at text endpoints (reverse: %s)",
  async (reverse) => {
    const source = "+ [x] __Done__\n+ [ ] Pending";
    const root = roots.create();
    await show(root, source);
    const start = root.querySelector("li strong")!.firstChild as Text;
    const end = root.querySelector("li:last-child")!.lastChild as Text;
    const selection = window.getSelection()!;
    if (reverse) selection.setBaseAndExtent(end, end.length, start, 0);
    else selection.setBaseAndExtent(start, 0, end, end.length);

    const fragment = extractFragment(selection.getRangeAt(0), "");
    selection.removeAllRanges();
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toBe(source);
  },
);

it("keeps task markers when only the first task item is selected", async () => {
  const root = roots.create();
  await show(root, "+ [x] Done\n+ [ ] Pending");
  const list = root.querySelector("ul")!;
  const range = document.createRange();
  range.setStart(list, 0);
  range.setEnd(list, 1);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toBe("* [x] Done");
});

it("keeps an unchecked marker when only the second task item is selected", async () => {
  const root = roots.create();
  await show(root, "+ [x] Done\n+ [ ] Pending");
  const list = root.querySelector("ul")!;
  const range = document.createRange();
  range.setStart(list, 1);
  range.setEnd(list, 2);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toBe("* [ ] Pending");
});

it("continues rendering chat soft wraps as line breaks", async () => {
  const root = roots.create();
  await show(root, "Wrapped prose\ncontinues here.");
  expect(root.querySelectorAll(".markdown p br")).toHaveLength(1);
});
