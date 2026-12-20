// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { describe, expect, it, onTestFinished, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

function show(root: HTMLDivElement, text: string) {
  return act(() => {
    roots.render(<Markdown text={text} enableSourceToggle={false} />, root);
  });
}

it.each([
  ["heading between paragraphs", "First.\r\n\r\n## Checks\r\n\r\nLast."],
  [
    "fence and soft break",
    "~~~ts info\r\nconst a = 1;\r\n~~~\r\n\r\nFirst\r\nsecond.",
  ],
  ["list", "- First\r\n  - Nested\r\n- Last"],
  ["table", "| A | B |\r\n| --- | --- |\r\n| 1 | 2 |"],
  ["lone CR", "First\r\r## Checks\r\rLast."],
  ["mixed endings", "First\r\nsecond\n\n## Checks\r\rLast."],
])(
  "renders %s identically after normalizing line endings",
  async (_name, text) => {
    const original = roots.create();
    const normalized = roots.create();
    await show(original, text);
    await show(normalized, text.replace(/\r\n?/g, "\n"));

    expect(original.innerHTML).toBe(normalized.innerHTML);
  },
);

it("preserves the rendered paragraph when CRLF arrives in separate chunks", async () => {
  const streamed = roots.create();
  const normalized = roots.create();
  await show(streamed, "a\r");
  const paragraph = streamed.querySelector("p")!;

  await show(streamed, "a\r\nb");
  await show(normalized, "a\nb");

  expect(streamed.innerHTML).toBe(normalized.innerHTML);
  expect(streamed.querySelector("p")).toBe(paragraph);
});

describe("stable Markdown blocks", () => {
  const fileParagraph = "B [f](/x/f.txt)";
  const fileAccess = { tid: 7, baseDir: "/x", ancestorPaths: [] };

  function mount(enableSourceToggle = false) {
    const root = roots.create();
    return {
      root,
      paragraphs: () => Array.from(root.querySelectorAll(".markdown p")),
      show: (text: string) =>
        act(() => {
          roots.render(
            <LocalFileContext.Provider value={fileAccess}>
              <Markdown
                text={text}
                stableBlocks
                enableSourceToggle={enableSourceToggle}
              />
            </LocalFileContext.Provider>,
            root,
          );
        }),
    };
  }

  it.each([false, true])(
    "keeps unchanged paragraphs and an open file expando with source toggle=%s",
    async (enableSourceToggle) => {
      vi.stubGlobal(
        "IntersectionObserver",
        class {
          observe() {}
          disconnect() {}
        },
      );
      onTestFinished(() => {
        vi.unstubAllGlobals();
      });
      const { paragraphs, show } = mount(enableSourceToggle);
      await show(`A\n\n${fileParagraph}`);
      const [a, b] = paragraphs();
      const text = b!.firstChild;
      const expando = () =>
        b!.querySelector<HTMLButtonElement>("button[aria-expanded]");
      expect(expando()?.getAttribute("aria-expanded")).toBe("false");
      await act(() => {
        expando()!.click();
      });
      expect(expando()?.getAttribute("aria-expanded")).toBe("true");

      await show(`N\n\nA\n\n${fileParagraph}`);
      const [inserted, shiftedA, shiftedB] = paragraphs();
      expect(inserted?.textContent).toBe("N");
      expect(shiftedA).toBe(a);
      expect(shiftedB?.firstChild).toBe(text);
      expect(expando()?.getAttribute("aria-expanded")).toBe("true");

      await show(`N\n\nA′\n\n${fileParagraph}`);
      expect(paragraphs()[1]?.textContent).toBe("A′");
      expect(paragraphs()[2]).toBe(b);
      expect(expando()?.getAttribute("aria-expanded")).toBe("true");
    },
  );

  it("preserves a selection inside an unchanged paragraph", async () => {
    const { paragraphs, show } = mount();
    await show(`A\n\n${fileParagraph}`);
    const text = paragraphs()[1]!.firstChild!;
    const selection = window.getSelection()!;
    onTestFinished(() => {
      selection.removeAllRanges();
    });
    selection.setBaseAndExtent(text, 0, text, 1);
    expect(selection.toString()).toBe("B");

    await show(`A′\n\n${fileParagraph}`);
    expect(paragraphs()[0]?.textContent).toBe("A′");
    expect(selection.toString()).toBe("B");
  });

  it.each([
    {
      before: "A\n\n## B [f](/x/f.txt)\n \nZ",
      after: "A\n\n## B [f](/x/f.txt)\n \n## Z",
      selector: "h2",
      selectionText: null,
    },
    {
      before: "First\n\n- Before [log](/workspace/run.log)\n    Try x ",
      after: "First\n\n- Before [log](/workspace/run.log)\n    Try x \n\nTail",
      selector: "li",
      selectionText: "Before",
    },
    {
      before: `    A\n\n${fileParagraph}\n\nC`,
      after: `    ${fileParagraph}\n\n${fileParagraph}\n\nC`,
      selector: "p",
      selectionText: "B",
    },
    {
      before: `# ${fileParagraph}\n \nC`,
      after: `Z\n\n# ${fileParagraph}\n \nC`,
      selector: "h1",
      selectionText: "B",
    },
    {
      before: `# ${fileParagraph}`,
      after: `# ${fileParagraph}\n \nC`,
      intermediate: `# ${fileParagraph}\n \n`,
      selector: "h1",
      selectionText: "B",
    },
    {
      before: `- a \n- ${fileParagraph} `,
      after: `- a \n- ${fileParagraph} \n\nZ`,
      selector: "li:nth-child(2)",
      selectionText: "B",
    },
    {
      before: `A\n\n${fileParagraph}\n\nC`,
      after: `A\n\n    ${fileParagraph}\n\n${fileParagraph}\n\nC`,
      selector: "p:has(button[aria-expanded])",
      selectionText: "B",
    },
    {
      before: `A\n\n${fileParagraph}`,
      after: `A\n\n\u00a0${fileParagraph}\n\n${fileParagraph}`,
      selector: "p:has(button[aria-expanded])",
      selectionText: "B",
      insertsLink: true,
    },
  ])(
    "keeps a $selector and its open expando across block edits",
    async ({
      before,
      after,
      intermediate,
      selector,
      selectionText,
      insertsLink,
    }) => {
      vi.stubGlobal(
        "IntersectionObserver",
        class {
          observe() {}
          disconnect() {}
        },
      );
      onTestFinished(() => {
        vi.unstubAllGlobals();
      });
      const { root, show } = mount();
      await show(before);
      const block = root.querySelector(selector)!;
      const expando = block.querySelector<HTMLButtonElement>(
        "button[aria-expanded]",
      )!;
      await act(() => {
        expando.click();
      });
      expect(expando.getAttribute("aria-expanded")).toBe("true");

      const selection = window.getSelection()!;
      const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
      const text = walker.nextNode()!;
      if (selectionText !== null) {
        selection.setBaseAndExtent(text, 0, text, selectionText.length);
        expect(selection.toString()).toBe(selectionText);
        onTestFinished(() => {
          selection.removeAllRanges();
        });
      }

      for (const edit of intermediate === undefined
        ? [after]
        : [intermediate, after]) {
        await show(edit);
        const matches = root.querySelectorAll(selector);
        expect(matches[insertsLink ? 1 : 0]).toBe(block);
        expect(block.querySelector("button[aria-expanded]")).toBe(expando);
        expect(expando.getAttribute("aria-expanded")).toBe("true");
        walker.currentNode = block;
        expect(walker.nextNode()).toBe(text);
        if (selectionText !== null) {
          expect(selection.anchorNode).toBe(text);
          expect(selection.focusNode).toBe(text);
          expect(selection.toString()).toBe(selectionText);
        }
      }
      if (insertsLink)
        expect(
          root
            .querySelector("p button[aria-expanded]")
            ?.getAttribute("aria-expanded"),
        ).toBe("false");
    },
  );

  it("keeps the first duplicate through appends and a non-prefix edit", async () => {
    const { paragraphs, show } = mount();
    await show("A\n\nD");
    const first = paragraphs()[1]!;
    const text = first.firstChild!;
    for (const edit of [
      "A\n\nD\n\nX",
      "A\n\nD\n\nX\n\nD",
      "Z\n\nD\n\nX\n\nD",
    ]) {
      await show(edit);
      expect(paragraphs()[1]).toBe(first);
      expect(first.firstChild).toBe(text);
    }
  });

  it("keeps code identity distinct across different indentation", async () => {
    const { root, show } = mount();
    const line = "x [r](/x/f.txt)";
    await show(`    ${line}\n\n# h\n\nC`);
    const pre = root.querySelector("pre")!;
    const code = pre.querySelector("code")!;
    await show(`     ${line}\n\n# h\n\n    ${line}\n\nC`);
    const [inserted, original] = root.querySelectorAll("pre");
    expect(inserted?.querySelector("code")?.textContent.startsWith(" ")).toBe(
      true,
    );
    expect(original).toBe(pre);
    expect(original?.querySelector("code")).toBe(code);
  });

  it("parses appended indented lines like a fresh document", async () => {
    const edited = mount();
    const fresh = mount();
    const finalText = "    A\n\n    D\n\nP";
    await edited.show("    A\n\n");
    await edited.show(finalText);
    await fresh.show(finalText);
    expect(edited.root.querySelectorAll("pre")).toHaveLength(1);
    expect(edited.root.innerHTML).toBe(fresh.root.innerHTML);
  });

  it("keeps both duplicate paragraphs when inserting between them", async () => {
    const { paragraphs, show } = mount();
    await show("D\n\nD");
    const [first, second] = paragraphs();
    expect(first).not.toBe(second);

    await show("D\n\nX\n\nD");
    const [left, , right] = paragraphs();
    expect(paragraphs().map((paragraph) => paragraph.textContent)).toEqual([
      "D",
      "X",
      "D",
    ]);
    expect(left).toBe(first);
    expect(right).toBe(second);
  });
});
