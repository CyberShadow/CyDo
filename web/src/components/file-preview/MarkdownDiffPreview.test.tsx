// @vitest-environment jsdom
import type { Root } from "mdast";
import renderToString from "preact-render-to-string";
import { MdastRenderer, StaticMarkdownContext } from "../MdastRenderer";
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { ownedRoots } from "../../test-support/preactAct";
import { withTaskLinks } from "../../test-support/taskLinks";
import { LocalFileContext } from "../LocalFileContext";
import { MarkdownDiffPreview } from "./MarkdownDiffPreview";

const roots = ownedRoots();

async function renderDiff(oldText: string, newText: string) {
  const root = roots.create();
  await act(() => {
    roots.render(
      withTaskLinks(
        <LocalFileContext.Provider
          value={{
            tid: 7,
            baseDir: "/workspace",
            ancestorPaths: [],
            openInFileViewer() {},
          }}
        >
          <MarkdownDiffPreview
            oldText={oldText}
            newText={newText}
            filePath="/workspace/docs/example.md"
            sourceText=""
            defaultSource={false}
          />
        </LocalFileContext.Provider>,
      ),
      root,
    );
  });
  return root.querySelector(".markdown-diff")!;
}

it("marks changed words within a rendered paragraph", async () => {
  const diff = await renderDiff(
    "The light is red today.",
    "The light is green today.",
  );

  expect(diff.querySelector("p del")?.textContent.trim()).toBe("red");
  expect(diff.querySelector("p ins")?.textContent.trim()).toBe("green");
});

it("marks removed and added rendered blocks", async () => {
  const diff = await renderDiff(
    "## Removed section\n\nKeep this paragraph.",
    "Keep this paragraph.\n\n> Added quotation",
  );

  expect(diff.querySelector("del h2, h2 del")?.textContent.trim()).toBe(
    "Removed section",
  );
  expect(
    Array.from(
      diff.querySelectorAll("ins blockquote, blockquote ins"),
      (element) => element.textContent.trim(),
    ),
  ).toContain("Added quotation");
});

it("drops raw script HTML and its contents", async () => {
  const script = "<script>alert(1)</script>";
  const diff = await renderDiff("", script);

  expect(diff.textContent).toBe("");
  expect(diff.querySelector("script")).toBeNull();
});

it("keeps a disclosure around changed Markdown in the rendered diff", async () => {
  const disclosure = (body: string) =>
    `<details>\n<summary>Details</summary>\n\n${body}\n\n</details>`;
  const diff = await renderDiff(
    disclosure("Old text."),
    disclosure("New text."),
  );

  expect(diff.querySelector("details > summary")?.textContent).toBe("Details");
  expect(diff.querySelector("details p del")?.textContent.trim()).toBe("Old");
  expect(diff.querySelector("details p ins")?.textContent.trim()).toBe("New");
});

it("opens external links safely in a new tab", async () => {
  const diff = await renderDiff("", "[Guide](https://example.org/guide)");
  const link = diff.querySelector("a");

  expect(link?.textContent).toBe("Guide");
  expect(link?.getAttribute("href")).toBe("https://example.org/guide");
  expect(link?.target).toBe("_blank");
  expect(link?.relList.contains("noopener")).toBe(true);
  expect(link?.relList.contains("noreferrer")).toBe(true);
});

it.each([
  ["local file", "[Notes](./notes.txt)", "Notes"],
  ["task", "[Related task](/task/5)", "Related task"],
  ["in-page anchor", "[Jump](#heading)", "Jump"],
])(
  "renders a %s link as inert text even with link providers",
  async (_kind, markdown, label) => {
    const diff = await renderDiff("", markdown);

    expect(diff.textContent.trim()).toBe(label);
    expect(diff.querySelector("a, button, figure, [role=link]")).toBeNull();
  },
);

it("marks Mermaid changes in fenced code", async () => {
  const diff = await renderDiff(
    "```mermaid\ngraph TD\n  A --> B\n```",
    "```mermaid\ngraph TD\n  A --> C\n```",
  );

  expect(diff.querySelector("pre code")?.textContent).toContain("graph TD");
  expect(
    diff.querySelector("del pre code, pre code del")?.textContent,
  ).toContain("B");
  expect(
    diff.querySelector("ins pre code, pre code ins")?.textContent,
  ).toContain("C");
  expect(diff.querySelector("svg")).toBeNull();
});

it.each([
  ["https:guide", "https://guide/"],
  ["http:/x", "http://x/"],
])("emits base-independent diff destinations for %s", async (url, expected) => {
  const diff = await renderDiff("", `[Guide](${url})`);
  const href = diff.querySelector("a")?.getAttribute("href");
  expect(href).toBe(expected);
  expect(new URL(href!, "https://cydo.example/tasks").origin).not.toBe(
    "https://cydo.example",
  );
});

it("renders hard breaks but not soft wraps in file diffs", async () => {
  const diff = await renderDiff(
    "Old soft\nwrap",
    "Soft wrap\ncontinues here.\n\nHard break\\\ncontinues here.",
  );
  const hard = [...diff.querySelectorAll("p")].find((p) =>
    p.textContent.startsWith("Hard break"),
  );
  expect(hard?.querySelectorAll("br")).toHaveLength(1);
  expect(diff.querySelectorAll("br")).toHaveLength(1);
});

it.each([
  ["www.example.com", "www.example.com"],
  ["me@example.com", "me@example.com"],
  ["[x](https://inner.example)", "x"],
])(
  "preserves the outer reference and display label %s in a diff",
  async (label, expected) => {
    const diff = await renderDiff(
      "",
      `[${label}][ref]\n\n[ref]: https://example.org`,
    );
    const [anchor, ...nested] = diff.querySelectorAll("a");
    expect(nested).toHaveLength(0);
    expect(anchor?.textContent).toBe(expected);
    expect(anchor?.getAttribute("href")).toBe("https://example.org/");
  },
);

it.each([
  ["[*inner*][ref]", "ref"],
  ["[*inner*][]", "*inner*"],
  ["[*inner*]", "*inner*"],
])(
  "unwraps a defined %s inside an inline link in the diff",
  async (inner, key) => {
    const diff = await renderDiff(
      "",
      `[outer ${inner}](https://outer.example)\n\n[${key}]: https://inner.example`,
    );
    expect(diff.querySelectorAll("a")).toHaveLength(1);
    expect(diff.querySelector("a")?.textContent).toBe("outer inner");
    expect(diff.querySelector("a em")?.textContent).toBe("inner");
  },
);

// The parser can flatten these inner references before they reach mdast.
it.each(["full", "collapsed", "shortcut"] as const)(
  "unwraps a nested %s reference inside a resolved outer reference in chat and static Markdown",
  async (referenceType) => {
    const ast: Root = {
      type: "root",
      children: [
        {
          type: "paragraph",
          children: [
            {
              type: "linkReference",
              identifier: "outer",
              referenceType: "full",
              children: [
                { type: "text", value: "outer " },
                {
                  type: "linkReference",
                  identifier: "inner",
                  referenceType,
                  children: [
                    {
                      type: "emphasis",
                      children: [{ type: "text", value: "inner" }],
                    },
                  ],
                },
              ],
            },
          ],
        },
        {
          type: "definition",
          identifier: "outer",
          url: "https://outer.example",
        },
        {
          type: "definition",
          identifier: "inner",
          url: "https://inner.example",
        },
      ],
    };
    const chat = roots.create();
    const rendered = (
      <MdastRenderer
        ast={ast}
        blockRanges={new Map()}
        source=""
        rawHtml={false}
      />
    );
    await act(() => {
      roots.render(rendered, chat);
    });
    const staticOutput = document.createElement("div");
    staticOutput.innerHTML = renderToString(
      <StaticMarkdownContext.Provider value={true}>
        <MdastRenderer
          ast={ast}
          blockRanges={new Map()}
          source=""
          rawHtml={false}
        />
      </StaticMarkdownContext.Provider>,
    );
    for (const preview of [chat, staticOutput]) {
      expect(preview.querySelectorAll("a")).toHaveLength(1);
      expect(preview.querySelector("a")?.textContent).toBe("outer inner");
      expect(preview.querySelector("a em")?.textContent).toBe("inner");
    }
  },
);

it("shows a literal footnote reference and labeled definition in the rendered diff", async () => {
  const diff = await renderDiff("", "See [^note].\n\n[^note]: Footnote text");
  expect(
    [...diff.querySelectorAll("p")].map((p) =>
      p.textContent.replaceAll("\u00a0", " "),
    ),
  ).toEqual(["See [^note].", "[^note]: Footnote text"]);
  expect(diff.querySelector("a")).toBeNull();
});

it.each(["", "\n"])(
  "renders exact diff fence text with trailing blank %j",
  async (blank) => {
    const fence = "```js\n  const alpha = 2;\n" + blank + "```";
    const diff = await renderDiff(fence, fence + "\n\nAdded prose.");
    expect(diff.querySelector("pre code")?.textContent).toBe(
      "  const alpha = 2;\n",
    );
  },
);
