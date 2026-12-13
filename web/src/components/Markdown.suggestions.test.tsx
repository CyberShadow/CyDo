// @vitest-environment jsdom
import {
  extractSuggestionTags,
  stripSuggestionTags,
} from "../lib/suggestionTags";
import { Markdown } from "./Markdown";
import { ToolCall } from "./ToolCall";
import { withTaskLinks } from "../test-support/taskLinks";

import { LocalFileContext } from "./LocalFileContext";
import { act } from "preact/test-utils";
import { expect, it, onTestFinished, vi } from "vitest";
import { conversationOutline } from "../conversationOutline";
import { HighlightGateContext } from "../highlight";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { ownedRoots } from "../test-support/preactAct";
import type { Block, DisplayMessage } from "../types";
import { rangeToMarkdown } from "../vendor/quote-selection";
import { extractFragment } from "../vendor/quote-selection/markdown";
import { AssistantMessage } from "./AssistantMessage";
import {
  createSuggestionChipStore,
  SuggestionChipContext,
} from "./SuggestionChip";
import { UserMessage } from "./UserMessage";

const roots = ownedRoots();
const tagged = "Want me to <suggestion>do `x`</suggestion>?";
const chip = '[role="button"]';

function assistant(text: string, streaming = false) {
  const block: Block = {
    itemId: "text",
    type: "text",
    text,
    completed: !streaming,
    creationOrder: 0,
  };
  const message: DisplayMessage = {
    id: "reply",
    type: "assistant",
    content: [],
    blockIds: [block.itemId],
    streaming,
  };
  return { block, message };
}

function show(
  root: HTMLDivElement,
  text: string,
  { streaming = false, readOnly = false, activate = (): void => {} } = {},
) {
  const { block, message } = assistant(text, streaming);
  const store = createSuggestionChipStore();
  store.setActions({ enabled: true, activate, drag: () => {} });
  return act(() => {
    roots.render(
      <HighlightGateContext.Provider value={false}>
        <SuggestionChipContext.Provider value={readOnly ? null : store}>
          <AssistantMessage
            topLevelSuggestionActions
            message={message}
            resolvedBlocks={[block]}
          />
        </SuggestionChipContext.Provider>
      </HighlightGateContext.Provider>,
      root,
    );
  });
}

it("renders one inline chip with formatted code and keeps the surrounding prose", async () => {
  const root = roots.create();
  await show(root, tagged);

  const paragraph = root.querySelector(".markdown p")!;
  const chips = paragraph.querySelectorAll(chip);
  expect(chips).toHaveLength(1);
  expect(chips[0]!.querySelector("code")?.textContent).toBe("x");
  expect(paragraph.textContent).toBe("Want me to do x?");
});

it.each([
  "Try <suggestion>do `x\r\ny`</suggestion>.",
  "> Try <suggestion>do `x\n> y`</suggestion>.",
  "- Try <suggestion>do `x\n  y`</suggestion>.",
])("keeps a multiline code body literal in %j", async (text) => {
  const root = roots.create();
  await show(root, text);
  expect(root.querySelector(".suggestion-chip")).toBeNull();
  expect(root.querySelector(".markdown")?.textContent).toContain(
    "<suggestion>",
  );
  expect(root.querySelector(".markdown")?.textContent).toContain(
    "</suggestion>",
  );
  expect(stripSuggestionTags(text)).toBe(text);
  expect(extractSuggestionTags(text)).toEqual([]);
});

it("renders a chip in each numbered list item", async () => {
  const root = roots.create();
  await show(
    root,
    "1. <suggestion>first</suggestion>\n2. <suggestion>second</suggestion>\n3. <suggestion>third</suggestion>",
  );

  const items = Array.from(root.querySelectorAll("ol > li"));
  expect(items.map((item) => item.querySelector(chip)?.textContent)).toEqual([
    "first",
    "second",
    "third",
  ]);
});

it.each([
  [
    "inline code",
    "Try `<suggestion>x</suggestion>`.",
    "code",
    "<suggestion>x</suggestion>",
  ],
  [
    "fenced code",
    "```\n<suggestion>x</suggestion>\n```",
    "pre code",
    "<suggestion>x</suggestion>\n",
  ],
  [
    "a body containing a link",
    "Try <suggestion>[docs](https://example.com)</suggestion>.",
    "p",
    "Try <suggestion>docs</suggestion>.",
  ],
  [
    "an unmatched opener in a completed message",
    "Try <suggestion>x",
    "p",
    "Try <suggestion>x",
  ],
] as const)("renders %s literally", async (_name, text, selector, expected) => {
  const root = roots.create();
  await show(root, text);

  expect(root.querySelector(".markdown " + selector)?.textContent).toBe(
    expected,
  );
  expect(root.querySelector(".markdown " + chip)).toBeNull();
});

it("suppresses only the pending opener until its closer arrives", async () => {
  const root = roots.create();
  const text = "Earlier <suggestion>x\n\nNow <suggestion>do `x`";
  await show(root, text, { streaming: true });

  const paragraphs = () => Array.from(root.querySelectorAll(".markdown p"));
  expect(paragraphs().map((p) => p.textContent)).toEqual([
    "Earlier <suggestion>x",
    "Now do x",
  ]);
  expect(root.querySelector(".markdown " + chip)).toBeNull();

  await show(root, text + "</suggestion>?", { streaming: true });
  expect(paragraphs().map((p) => p.textContent)).toEqual([
    "Earlier <suggestion>x",
    "Now do x?",
  ]);
  expect(paragraphs()[1]?.querySelector(chip)?.textContent).toBe("do x");
});

it("keeps suggestion tags literal in user messages rendered as Markdown", async () => {
  const root = roots.create();
  await act(() => {
    roots.render(
      <UserMessage
        message={{
          id: "prompt",
          type: "user",
          isSynthetic: true,
          content: [{ type: "text", text: tagged }],
        }}
      />,
      root,
    );
  });
  expect(root.querySelector(".user-message p")?.textContent).toBe(
    "Want me to <suggestion>do x</suggestion>?",
  );
  expect(root.querySelector(".user-message " + chip)).toBeNull();
});

it("keeps directive-tail source intact in document mode", async () => {
  const root = roots.create();
  const text =
    ":::note\nplain\n:::\nTry <suggestion>do it</suggestion> and [b][ref].";
  await act(() => {
    roots.render(<Markdown text={text} documentMode />, root);
  });
  const reply = root.querySelector(".markdown > p:last-child");
  expect(reply?.textContent).toBe("Try do it and [b][ref].");
  expect(reply?.getAttribute("data-markdown")).toBe(
    "Try <suggestion>do it</suggestion> and [b][ref].",
  );
  expect(root.querySelector(".suggestion-chip")).toBeNull();
});

it("renders the formatted label as plain prose without a chip context", async () => {
  const root = roots.create();
  await show(root, tagged, { readOnly: true });

  const paragraph = root.querySelector(".markdown p")!;
  expect(paragraph.textContent).toBe("Want me to do x?");
  expect(paragraph.querySelector("code")?.textContent).toBe("x");
  expect(paragraph.querySelector(chip)).toBeNull();
});

it.each([
  ["the whole paragraph", 0, "Want me to do `` x ``?"],
  [
    "part of the paragraph across the chip",
    "Want ".length,
    "me to do `` x ``?",
  ],
] as const)("copies Markdown for %s", async (_name, start, expected) => {
  const root = roots.create();
  await show(root, "Want me to <suggestion>do `` x ``</suggestion>?");
  const paragraph = root.querySelector(".markdown p")!;
  const range = document.createRange();
  range.setStart(paragraph.firstChild!, start);
  range.setEnd(paragraph.lastChild!, 1);

  expect(rangeToMarkdown(range)).toBe(expected);
});

it("copies a partial label and its code through the chip boundary", async () => {
  const root = roots.create();
  await show(
    root,
    "Should I <suggestion>send `cydo/65101` to the integrator</suggestion>?",
  );
  const paragraph = root.querySelector(".markdown p")!;
  const label = paragraph.querySelector(
    ".suggestion-chip .local-file-link-label",
  )!;
  const range = document.createRange();
  range.setStart(label.firstChild!, 2);
  range.setEnd(paragraph.lastChild!, 1);
  const fragment = extractFragment(range, "");
  expect(fragment.querySelector("[draggable]")).toBeNull();
  expect(fragment.querySelector("code")?.textContent).toBe("cydo/65101");
  expect(rangeToMarkdown(range)).toBe("nd `cydo/65101` to the integrator?");
});

it("omits suggestion delimiters from the assistant's outline preview", () => {
  const { block, message } = assistant(tagged);
  const outline = conversationOutline({
    messages: [message],
    blocks: new Map([[block.itemId, block]]),
  });
  expect(outline.map((entry) => entry.preview)).toEqual(["Want me to do `x`?"]);
});

it.each([
  ["Try <suggestion>outer *<suggestion>inner</suggestion>*.", ["inner"]],
  ["Try <suggestion>outer **<suggestion>inner</suggestion>**.", ["inner"]],
  [
    "Try [<suggestion>docs](./guide.md) or <suggestion>do it</suggestion>.",
    ["do it"],
  ],
  [
    "Try <suggestion>outer [docs</suggestion>](./guide.md) then <suggestion>inner</suggestion>.",
    ["inner"],
  ],
] as const)(
  "keeps pairing in the original phrasing scope for %j",
  async (text, expected) => {
    const root = roots.create();
    await show(root, text);
    expect(
      Array.from(root.querySelectorAll(".suggestion-chip"), (chip) =>
        chip.getAttribute("data-markdown"),
      ),
    ).toEqual(expected);
  },
);

it.each([false, true])(
  "pairs siblings independently of an unmatched opener in another list (streaming: %s)",
  async (streaming) => {
    const root = roots.create();
    for (const text of [
      "Try *<suggestion>unfinished* then <suggestion>do it</suggestion>.",
      "Earlier <suggestion>unfinished\nNow <suggestion>do it</suggestion>.",
    ]) {
      await show(root, text, { streaming });
      const chips = root.querySelectorAll(".suggestion-chip");
      expect(chips).toHaveLength(1);
      expect(chips[0]?.getAttribute("data-markdown")).toBe("do it");
    }
  },
);

it("uses the next eligible opener and leaves the earlier opener literal", async () => {
  const root = roots.create();
  await show(root, "Try <suggestion>outer <suggestion>inner</suggestion>.");
  expect(root.querySelector(".markdown p")?.textContent).toBe(
    "Try <suggestion>outer inner.",
  );
  expect(
    root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
  ).toBe("inner");
});

it.each([
  ["~~~", "\u2028"],
  ["```", "\u2029"],
])(
  "preserves copy and quote source for a %s fence containing %j",
  async (fence, separator) => {
    const root = roots.create();
    const code = `${fence}text${separator}meta\n<suggestion>literal</suggestion>\n${fence}`;
    await show(root, code + "\n\nAfter <suggestion>send this</suggestion>.");
    const block = root.querySelector(".code-pre-wrap")!;
    expect(block.getAttribute("data-markdown")).toBe(code);
    const range = document.createRange();
    range.selectNode(block);
    expect(rangeToMarkdown(range)).toBe(code);
    expect(
      root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
    ).toBe("send this");
  },
);

it.each([
  ["~~~", "> ~~~", ""],
  ["```", "- ```", ""],
  ["~~~", "1. ~~~", ""],
  ["~~~", "> - ~~~", "> "],
])(
  "preserves copy and quote source for a %s fence containing %s",
  async (fence, falseCloser, prefix) => {
    const root = roots.create();
    const code = [
      prefix + fence,
      falseCloser,
      prefix + "<suggestion>literal</suggestion>",
      prefix + fence,
    ].join("\n");
    await show(root, code + "\n\nTry <suggestion>reply</suggestion>.");
    const block = root.querySelector(prefix ? "blockquote" : ".code-pre-wrap")!;
    expect(block.getAttribute("data-markdown")).toBe(code);
    const range = document.createRange();
    range.selectNode(block);
    expect(rangeToMarkdown(range)).toBe(code);
    expect(
      root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
    ).toBe("reply");
  },
);

it("uses the inline tokens' normalized whitespace in the payload", async () => {
  const root = roots.create();
  await show(root, "Try <suggestion>use a\u00a0b &amp; c</suggestion>.");
  expect(
    root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
  ).toBe("use a b &amp; c");
});

it.each(["    ", "\t"])(
  "completes a streamed list chip begun on a %j continuation ending in a space",
  async (indent) => {
    const root = roots.create();
    const prefix = `- Before\n${indent}Try <suggestion>do `;
    await show(root, prefix, { streaming: true });
    expect(root.querySelector(".suggestion-chip")).toBeNull();
    await show(root, prefix + "it</suggestion>.", { streaming: true });
    expect(
      root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
    ).toBe("do it");
  },
);

it.each([
  "",
  "  ",
  "> ",
  "> > ",
  "- ",
  "1. ",
  "- > ",
  "> 1. ",
  "# ",
  "Try ",
  "Try *",
])(
  "hides an exact bare opener boundary after %j only while pending",
  async (lead) => {
    const root = roots.create();
    const prefix = lead + "<suggestion>";
    await show(root, prefix);
    expect(root.querySelector(".markdown")?.textContent).toContain(
      "<suggestion>",
    );
    await show(root, prefix, { streaming: true });
    expect(root.querySelector(".markdown")?.textContent).not.toContain(
      "<suggestion>",
    );
    await show(
      root,
      prefix + "do it</suggestion>" + (lead.endsWith("*") ? "*" : ""),
      { streaming: true },
    );
    expect(
      root.querySelector(".suggestion-chip")?.getAttribute("data-markdown"),
    ).toBe("do it");
  },
);

it("settles to one chip after every split of both delimiters", async () => {
  const root = roots.create();
  const value = "Try <suggestion>do `` a`b ``</suggestion>.";
  for (let split = 1; split < value.length; split++) {
    await show(root, value.slice(0, split), { streaming: true });
    await show(root, value, { streaming: true });
    expect(
      [...root.querySelectorAll(".suggestion-chip")].map((el) =>
        el.getAttribute("data-markdown"),
      ),
      `split ${split}`,
    ).toEqual(["do `` a`b ``"]);
  }
});

it("keeps literal tags in thinking prose and a chat-mode tool Markdown payload", async () => {
  const root = roots.create();
  const { block, message } = assistant(tagged);
  await act(() => {
    roots.render(
      <HighlightGateContext.Provider value={false}>
        <AssistantMessage
          message={message}
          resolvedBlocks={[{ ...block, type: "thinking" } as Block]}
        />
        <Markdown text={tagged} />
        {withTaskLinks(
          <ToolCall
            name="WebFetch"
            driver="claude"
            toolUseId="tool"
            input={{ url: "https://example.test/" }}
            result={{
              toolUseId: "tool",
              content: [{ type: "text", text: tagged }],
            }}
          />,
        )}
      </HighlightGateContext.Provider>,
      root,
    );
  });
  expect(root.querySelectorAll(".suggestion-chip")).toHaveLength(0);
  expect(root.textContent.match(/<suggestion>/g)).toHaveLength(3);
});

it("does not drop the earlier valid pair following unrelated nested syntax", async () => {
  const root = roots.create();
  const text =
    "Try <suggestion>first</suggestion> and <suggestion>open *nested*";
  await show(root, text, { streaming: true });
  expect(root.querySelector(".markdown p")?.textContent).toBe(
    "Try first and open nested",
  );
  expect(root.querySelectorAll(".suggestion-chip")).toHaveLength(1);
  await show(root, text);
  expect(root.querySelector(".markdown p")?.textContent).toBe(
    "Try first and <suggestion>open nested",
  );
});

it("does not delete ordinary text following a Directive with duplicate raw offsets", async () => {
  const root = roots.create();
  const text =
    ":::note\nplain\n:::\nAfter\n\nThen <suggestion>one</suggestion>.\n\nLast part.";
  const activate = vi.fn();
  await show(root, text, { activate });
  const chip = root.querySelector<HTMLElement>(".suggestion-chip")!;
  expect(chip.textContent).toBe("one");
  expect(chip.getAttribute("data-markdown")).toBe("one");
  await act(() => {
    chip.click();
  });
  expect(activate).toHaveBeenCalledExactlyOnceWith("one", false);
  const paragraph = chip.closest("p")!;
  expect(paragraph.getAttribute("data-markdown")).toBe("Then one.");
  const range = document.createRange();
  range.selectNode(paragraph);
  expect(rangeToMarkdown(range)).toBe("Then one.");
  expect(extractSuggestionTags(text)).toEqual(["one"]);
  expect(stripSuggestionTags(text)).toBe(
    text.replace("<suggestion>one</suggestion>", "one"),
  );
});

it.each([
  [
    "separate inner pair",
    "*<suggestion>inner</suggestion>* tail</suggestion>.",
    false,
    ["inner"],
  ],
  ["closed invalid pair", "tail</suggestion>.", true, []],
] as const)(
  "preserves pairing for a %s across an expanded preview",
  async (_name, tail, streaming, expected) => {
    stubIntersectionObserver();
    onTestFinished(() => {
      vi.unstubAllGlobals();
    });
    const text = `Try <suggestion>outer ![guide](/w/guide.png)\n${tail}`;
    const root = roots.create();
    const store = createSuggestionChipStore();
    store.setActions({ enabled: true, activate: () => {}, drag: () => {} });
    await act(() => {
      roots.render(
        <LocalFileContext.Provider
          value={{
            tid: 7,
            baseDir: "/w",
            ancestorPaths: [],
            openInFileViewer: () => {},
          }}
        >
          <SuggestionChipContext.Provider value={store}>
            <Markdown
              text={text}
              suggestions
              streaming={streaming}
              enableSourceToggle={false}
            />
          </SuggestionChipContext.Provider>
        </LocalFileContext.Provider>,
        root,
      );
    });
    const [first, continuation] = root.querySelectorAll(".markdown > p");
    expect(
      first?.nextElementSibling?.matches("figure.local-file-expansion"),
    ).toBe(true);
    expect(first?.textContent).toContain("<suggestion>outer");
    expect(
      Array.from(continuation!.querySelectorAll(".suggestion-chip"), (chip) =>
        chip.getAttribute("data-markdown"),
      ),
    ).toEqual(expected);
  },
);
