// @vitest-environment jsdom
import { createIncremarkParser } from "@incremark/core";
import { render } from "preact";
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { Markdown } from "./Markdown";
import { SuggestionMarkedAstBuilder } from "../lib/markdownParser";
import {
  extractSuggestionTags,
  stripSuggestionTags,
  suggestionsForBlock,
} from "../lib/suggestionTags";
import {
  createSuggestionChipStore,
  SuggestionChipContext,
} from "./SuggestionChip";
import { rangeToMarkdown } from "../vendor/quote-selection";
import { extractFragment } from "../vendor/quote-selection/markdown";
import type { Nodes } from "mdast";

const literal = "<suggestion>literal</suggestion>";
const payload = "send `x` **now**";
const chip = "<suggestion>" + payload + "</suggestion>";
const options = {
  astBuilder: SuggestionMarkedAstBuilder,
  gfm: true,
  breaks: true,
};
const normalized = (s: string) => s.replace(/\r\n?/g, "\n");
function ast(s: string) {
  return createIncremarkParser(options).append(normalized(s)).ast;
}
function hasCode(node: Nodes, value: string): boolean {
  if (node.type === "code") return node.value.includes(value);
  return (
    "children" in node && node.children.some((child) => hasCode(child, value))
  );
}

function copyWithBlockLineBreaks(range: Range): string {
  const selection = window.getSelection()!;
  // A Chromium selection over layout 4 puts the quoted list's pre and the
  // following paragraph on separate lines. jsdom only joins their text.
  const renderedText = vi
    .spyOn(selection, "toString")
    .mockImplementation(() => {
      const fragment = selection.getRangeAt(0).cloneContents();
      for (const pre of fragment.querySelectorAll("pre")) {
        pre.before("\n");
        pre.after("\n");
      }
      return fragment.textContent;
    });
  try {
    return rangeToMarkdown(range);
  } finally {
    renderedText.mockRestore();
  }
}

it("checks generated valid fence shapes against the actual renderer, copy and quote", async () => {
  const layouts = [
    { before: "", open: "", code: "", close: "", decoy: "> ", after: "" },
    { before: "", open: "   ", code: "", close: "  ", decoy: "- ", after: "" },
    {
      before: "",
      open: "> ",
      code: "> ",
      close: ">   ",
      decoy: "> > ",
      after: "> ",
    },
    {
      before: "",
      open: "> > ",
      code: "> > ",
      close: " >  > ",
      decoy: "> > - ",
      after: "> > ",
    },
    {
      before: "",
      open: "- ",
      code: "  ",
      close: "  ",
      decoy: "  > ",
      after: "  ",
    },
    {
      before: "",
      open: "12) ",
      code: "    ",
      close: "     ",
      decoy: "    + ",
      after: "    ",
    },
    {
      before: "",
      open: "> + ",
      code: ">   ",
      close: ">    ",
      decoy: ">   > ",
      after: ">   ",
    },
    {
      before: "",
      open: "- > ",
      code: "  > ",
      close: "   > ",
      decoy: "  > - ",
      after: "  > ",
    },
    {
      before: "",
      open: "> - >  ",
      code: ">   > ",
      close: ">   > ",
      decoy: ">   > + ",
      after: ">   > ",
    },
    {
      before: "",
      open: "- - > - ",
      code: "    >   ",
      close: "    >    ",
      decoy: "    >   > ",
      after: "    >   ",
    },
    {
      before: "100. before",
      open: "     ",
      code: "     ",
      close: "     ",
      decoy: "     > ",
      after: "     ",
    },
    {
      before: "> 100. before",
      open: ">      ",
      code: ">      ",
      close: ">       ",
      decoy: ">      > ",
      after: ">      ",
    },
    {
      before: "- before",
      open: "    ",
      code: "  ",
      close: "    ",
      decoy: "  > ",
      after: "  ",
    },
    {
      before: "- before",
      open: "  - ",
      code: "    ",
      close: "    ",
      decoy: "    > ",
      after: "    ",
    },
    {
      before: "- before",
      open: "\t",
      code: "\t",
      close: "\t",
      decoy: "\t> ",
      after: "\t",
    },
  ];
  const failures = new Map<number, unknown>();
  let tested = 0;
  for (const [layoutIndex, layout] of layouts.entries()) {
    for (const char of ["`", "~"])
      for (const length of [3, 4, 8]) {
        for (const delta of [0, 3])
          for (const eol of ["\n", "\r\n", "\r"]) {
            for (const trailing of ["", "  ", "\t"]) {
              const run = char.repeat(length);
              const closer = char.repeat(length + delta);
              const fence = [
                layout.open + run + " text",
                layout.code + run + " still code",
                layout.code + (char === "`" ? "~" : "`").repeat(length),
                layout.code + char.repeat(length - 1),
                layout.decoy + closer,
                layout.code + literal,
                layout.close + closer + trailing,
              ];
              const build = (text: string) =>
                [
                  ...(layout.before ? [layout.before, layout.code] : []),
                  ...fence,
                  layout.code,
                  layout.after + "Try " + text + ".",
                  "",
                  "# Next " + text,
                ].join(eol);
              const input = build(chip);
              const root = ast(input);
              // Compare only layouts the parser recognizes as explicit fenced code
              // followed by both suggestions.
              if (!hasCode(root, literal)) continue;
              const rendered = root.children.flatMap((block) =>
                Array.from(
                  suggestionsForBlock(block).pairs.values(),
                  ({ body }) => body,
                ),
              );
              if (
                JSON.stringify(rendered) !== JSON.stringify([payload, payload])
              )
                continue;
              tested++;
              const scanned = extractSuggestionTags(input);
              const stripped = stripSuggestionTags(input);
              const mount = document.createElement("div");
              document.body.appendChild(mount);
              const store = createSuggestionChipStore();
              await act(() => {
                render(
                  <SuggestionChipContext.Provider value={store}>
                    <Markdown suggestions staticRendering text={input} />
                  </SuggestionChipContext.Provider>,
                  mount,
                );
              });
              const domBodies = Array.from(
                mount.querySelectorAll(".suggestion-chip"),
                (el) => el.getAttribute("data-markdown"),
              );
              const selection = document.createRange();
              const markdown = mount;
              selection.selectNodeContents(markdown);
              const copied = copyWithBlockLineBreaks(selection);
              const fragment = extractFragment(selection, "");
              const result = {
                scanned,
                strippedMatches: stripped === build(payload),
                domBodies,
                copiedHasLiteral: copied.includes(literal),
                copiedChipTags: copied.includes(chip),
                fragmentChipTags: Array.from(
                  fragment.querySelectorAll("[data-markdown]"),
                ).some((el) =>
                  el.getAttribute("data-markdown")!.includes(chip),
                ),
              };
              await act(() => {
                render(null, mount);
              });
              mount.remove();
              if (
                !failures.has(layoutIndex) &&
                (JSON.stringify(scanned) !== JSON.stringify(rendered) ||
                  !result.strippedMatches ||
                  JSON.stringify(domBodies) !== JSON.stringify(rendered) ||
                  !result.copiedHasLiteral ||
                  result.copiedChipTags ||
                  result.fragmentChipTags)
              ) {
                failures.set(layoutIndex, { input, result, copied });
              }
            }
          }
      }
  }
  expect(tested).toBe(1368);
  expect([...failures]).toEqual([]);
});
