// @vitest-environment jsdom
import { serverEndpoints } from "../serverEndpoints";
import { act } from "preact/test-utils";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { Markdown } from "./Markdown";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import "../test-support/shikiFullTokenization";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { joinSourceHighlight } from "../test-support/sourceHighlight";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type TaskState } from "../types";
import { ThemeContext } from "../useTheme";
import { LocalFileContext } from "./LocalFileContext";
import { ApplyPatchChanges } from "./FileChangeRow";
import { ToolCall } from "./ToolCall";

const roots = ownedRoots();
const fetchMock = vi.fn<typeof fetch>(() => new Promise(() => {}));

beforeEach(() => {
  fetchMock.mockClear();
  vi.stubGlobal("fetch", fetchMock);
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      constructor(
        private readonly callback: (
          entries: { isIntersecting: boolean }[],
        ) => void,
      ) {}

      observe() {
        this.callback([{ isIntersecting: true }]);
      }

      disconnect() {}
    },
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
});

async function mountResult(
  name: string,
  input: Record<string, unknown>,
  content: string,
  toolServer?: string,
  tasks?: Map<string, TaskState>,
) {
  const root = roots.create();
  await act(() => {
    roots.render(
      withTaskLinks(
        <ThemeContext.Provider value="dark">
          <LocalFileContext.Provider
            value={{
              tid: 7,
              baseDir: "/workspace",
              agentCwd: "/agent",
              ancestorPaths: [],
              openInFileViewer() {},
            }}
          >
            <ToolCall
              name={name}
              driver="claude"
              toolServer={toolServer}
              toolUseId="tool-result-links"
              input={input}
              result={{
                toolUseId: "tool-result-links",
                content: [{ type: "text", text: content }],
              }}
            />
          </LocalFileContext.Provider>
        </ThemeContext.Provider>,
        { tasks },
      ),
      root,
    );
  });
  if (name === "Read") {
    await act(() => {
      root.querySelector<HTMLElement>(".tool-result-header")!.click();
    });
  }
  return root.querySelector(".tool-result-container")!;
}

it("resolves WebFetch result links against the fetched URL without local previews", async () => {
  const result = await mountResult(
    "WebFetch",
    { url: "https://example.org/docs/index.html" },
    "[Relative](guide.md) [Root-relative](/downloads/report.txt) " +
      "[Absolute](https://example.net/other.md) ![Diagram](diagram.png)",
  );

  const links = Array.from(result.querySelectorAll("a"));
  expect(
    links.map((link) => [link.textContent, link.getAttribute("href")]),
  ).toEqual([
    ["Relative", "https://example.org/docs/guide.md"],
    ["Root-relative", "https://example.org/downloads/report.txt"],
    ["Absolute", "https://example.net/other.md"],
  ]);
  for (const link of links) {
    expect(link.getAttribute("data-markdown-destination")).toBe(link.href);
    expect(link.target).toBe("_blank");
    expect(link.relList.contains("noopener")).toBe(true);
    expect(link.relList.contains("noreferrer")).toBe(true);
  }
  expect(result.querySelector('img[alt="Diagram"]')?.getAttribute("src")).toBe(
    "https://example.org/docs/diagram.png",
  );
  expect(
    result
      .querySelector('img[alt="Diagram"]')
      ?.getAttribute("data-markdown-destination"),
  ).toBe("https://example.org/docs/diagram.png");
  expect(
    result.querySelector("button[aria-expanded], .local-file-expansion"),
  ).toBeNull();
  expect(fetchMock).not.toHaveBeenCalled();
});

it("renders a task-shaped WebFetch link as an ordinary web link", async () => {
  const result = await mountResult(
    "WebFetch",
    { url: "https://example.org/docs/index.html" },
    "[Related task](/task/5)",
  );

  const link = result.querySelector("a");
  expect(link?.getAttribute("href")).toBe("https://example.org/task/5");
  expect(link?.textContent).toBe("Related task");
  expect(result.querySelector(".task-link-chip")).toBeNull();
});

it("renders a task link in a CyDo tool result as a chip", async () => {
  const result = await mountResult(
    "Ask",
    { question: "Where is the report?" },
    JSON.stringify({ message: "See [the report task](/task/5)." }),
    "cydo",
  );

  const chip = result.querySelector("a.task-link-chip");
  expect(chip?.getAttribute("href")).toBe("/task/5");
});

it("uses the child directory and tid for file and bare commit links in a Task result", async () => {
  const child = { ...makeTaskState(8), effectiveCwd: "/child/worktree" };
  const result = await mountResult(
    "Task",
    { tasks: [{ task_type: "spike", description: "Investigate" }] },
    JSON.stringify({
      status: "success",
      tid: 8,
      summary: "[Report](docs/report.md) [Fix](x-git-object:9c1cb40d)",
    }),
    "cydo",
    new Map([[child.uuid, child]]),
  );

  const file = result.querySelector<HTMLAnchorElement>(".markdown a");
  expect(file?.textContent).toBe("Report");
  expect(file?.getAttribute("href")).toBe(
    `${serverEndpoints.liveFile}?tid=8&path=%2Fchild%2Fworktree%2Fdocs%2Freport.md`,
  );
  expect(result.querySelector('button[aria-label^="Open "]')).toBeNull();

  await act(() => {
    result
      .querySelector<HTMLButtonElement>(
        'button[aria-label="Expand commit 9c1cb40"]',
      )!
      .click();
  });
  expect(fetchMock.mock.calls.map(([url]) => url)).toContain(
    `${serverEndpoints.gitCommit}?tid=8&hash=9c1cb40d&repository=%2Fchild%2Fworktree`,
  );
});

it("explains why Task result links are unavailable when child metadata is missing", async () => {
  const result = await mountResult(
    "Task",
    { tasks: [{ task_type: "spike", description: "Investigate" }] },
    JSON.stringify({
      status: "success",
      tid: 8,
      summary: "[Report](docs/report.md)",
    }),
    "cydo",
  );

  const link = result.querySelector(".markdown span.local-file-link-inert");
  expect(link?.textContent).toBe("Report");
  expect(link?.getAttribute("title")).toMatch(/child task.*unavailable/i);
  expect(fetchMock).not.toHaveBeenCalled();
});

it("resolves WebFetch destinations without URL.parse", async () => {
  vi.stubGlobal(
    "URL",
    Object.assign(class extends URL {}, { parse: undefined }),
  );

  const result = await mountResult(
    "WebFetch",
    { url: "https://example.org/docs/page.html" },
    "[Guide](guide.md) [Invalid](https://%)",
  );

  expect(result.querySelectorAll("a")).toHaveLength(1);
  expect(result.querySelector("a")?.getAttribute("href")).toBe(
    "https://example.org/docs/guide.md",
  );
  expect(result.textContent).toContain("Invalid");
});

it.each([
  { input: {}, error: "WebFetch requires a URL string" },
  { input: { url: 123 }, error: "WebFetch requires a URL string" },
  { input: { url: "/docs/page.html" }, error: TypeError },
  {
    input: { url: "file:///docs/page.html" },
    error: "WebFetch requires an HTTP(S) URL",
  },
])("rejects an invalid WebFetch base in $input", async ({ input, error }) => {
  await expect(
    mountResult("WebFetch", input, "Text without links"),
  ).rejects.toThrow(error);
});

it("renders Agent result file references as inert text despite the task cwd", async () => {
  const result = await mountResult(
    "Agent",
    { description: "Summarize" },
    "[Relative report](docs/report.md) [Absolute notes](/workspace/notes.txt) " +
      "![Diagram](diagram.png)",
  );

  expect(
    result.querySelector("p")?.textContent.replace(/\s+/g, " ").trim(),
  ).toBe("Relative report Absolute notes Diagram");
  expect(
    result.querySelector(
      "a, img, button[aria-expanded], .local-file-expansion",
    ),
  ).toBeNull();
  expect(fetchMock).not.toHaveBeenCalled();
});

it.each(["", "\n"])(
  "highlights and copies exact Read fence text with trailing blank %j",
  async (blank) => {
    const source = [
      "```js",
      "  const value = 42;",
      ...(blank ? [""] : []),
      "```",
    ]
      .map((line, index) => `${index + 1}→${line}`)
      .join("\n");
    const result = await mountResult(
      "Read",
      { file_path: "/workspace/docs/example.md" },
      source,
    );

    const code = result.querySelector(".markdown pre code");
    await actPoll({
      description: "Read Markdown fence syntax highlighting",
      ready: () => code?.querySelector("span[style*='color']") != null,
    });
    const coloredTokens = [...code!.querySelectorAll("span[style*='color']")];
    expect(coloredTokens.map((token) => token.textContent)).toContain("const");
    expect(code?.textContent).toBe("  const value = 42;\n");

    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    const copy = result.querySelector<HTMLButtonElement>(
      '.markdown button[title="Copy to clipboard"]',
    )!;
    await act(() => {
      copy.click();
    });
    expect(writeText).toHaveBeenCalledExactlyOnceWith(code?.textContent);
    await joinSourceHighlight(result);
  },
);

it("resolves a Markdown Read link against the read file's directory", async () => {
  const result = await mountResult(
    "Read",
    { file_path: "docs/example.md" },
    "     1→[Notes](./notes.txt)",
  );

  const link = result.querySelector(".markdown a");
  expect(link?.textContent).toBe("Notes");
  expect(link?.getAttribute("href")).toBe(
    `${serverEndpoints.liveFile}?tid=7&path=%2Fagent%2Fdocs%2Fnotes.txt`,
  );
  await joinSourceHighlight(result);
});

it("preserves hard breaks but not soft wraps in Markdown Read results", async () => {
  const result = await mountResult(
    "Read",
    { file_path: "/workspace/docs/example.md" },
    "1→Wrapped prose\n2→continues here.\n3→\n4→Hard break  \n5→continues here.",
  );
  const [soft, hard] = [...result.querySelectorAll(".markdown p")];
  expect(soft?.textContent).toBe("Wrapped prose\ncontinues here.");
  expect(soft?.querySelector("br")).toBeNull();
  expect(hard?.querySelectorAll("br")).toHaveLength(1);
  await joinSourceHighlight(result);
});

it("renders Write preview soft wraps without a line break", async () => {
  const root = roots.create();
  const content = "Wrapped prose\ncontinues here.";
  await act(() => {
    roots.render(
      <ToolCall
        name="Write"
        driver="claude"
        toolUseId="write-note"
        input={{ file_path: "/workspace/notes.md", content }}
      />,
      root,
    );
  });
  const paragraph = root.querySelector(".write-content-markdown p");
  expect(paragraph?.textContent).toBe(content);
  expect(paragraph?.querySelector("br")).toBeNull();
  await joinSourceHighlight(root);
});

it("renders an added Markdown patch's soft wrap without a line break", async () => {
  const root = roots.create();
  const patchText =
    "*** Begin Patch\n*** Add File: /workspace/notes.md\n+Wrapped prose\n+continues here.\n*** End Patch";
  await act(() => {
    roots.render(
      <ApplyPatchChanges patchText={patchText} alwaysShowMeta={false} />,
      root,
    );
  });
  const paragraph = root.querySelector(".write-content-markdown p");
  expect(paragraph?.textContent.trimEnd()).toBe(
    "Wrapped prose\ncontinues here.",
  );
  expect(paragraph?.querySelector("br")).toBeNull();
  await joinSourceHighlight(root);
});

it.each([
  {
    agentCwd: "/agent",
    expectedHref: `${serverEndpoints.liveFile}?tid=7&path=%2Fagent%2Fdocs%2Fnotes.txt`,
  },
  { agentCwd: undefined, expectedHref: undefined },
])(
  "uses the session directory $agentCwd for added patch documents",
  async ({ agentCwd, expectedHref }) => {
    const root = roots.create();
    const patchText =
      "*** Begin Patch\n*** Add File: docs/report.md\n+[Notes](notes.txt)\n*** End Patch";
    await act(() => {
      roots.render(
        <LocalFileContext.Provider
          value={{ tid: 7, baseDir: "/workspace", agentCwd, ancestorPaths: [] }}
        >
          <ApplyPatchChanges patchText={patchText} alwaysShowMeta={false} />
        </LocalFileContext.Provider>,
        root,
      );
    });

    const content = root.querySelector(".write-content-markdown")!;
    expect(content.textContent).toBe("Notes");
    expect(content.querySelector("a")?.getAttribute("href")).toBe(expectedHref);
    expect(content.querySelector(".local-file-link-inert")?.textContent).toBe(
      expectedHref === undefined ? "Notes" : undefined,
    );
    await joinSourceHighlight(root);
  },
);

it("preserves table, hard break and loose list source in a full Markdown Read quote", async () => {
  const blocks = [
    "| File |\n| --- |\n| [Setup](./setup.md) |",
    "First line.  \nSecond line.",
    "- First paragraph.\n\n  Second paragraph.\n\n- Next item.",
  ];
  const input = blocks.join("\n\n");
  const read = await mountResult(
    "Read",
    { file_path: "/workspace/docs/README.md" },
    input
      .split("\n")
      .map((line, i) => `${i + 1}→${line}`)
      .join("\n"),
  );
  const range = document.createRange();
  range.selectNodeContents(read.querySelector(".markdown")!);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);

  // jsdom Selection omits the block spacing Chromium inserts between paragraphs.
  const quotedBlocks = Array.from(
    fragment.children,
    (node) => node.textContent,
  );
  expect(quotedBlocks).toEqual(blocks);
  const quote = quotedBlocks
    .join("\n\n")
    .split("\n")
    .map((line) => `> ${line}`)
    .join("\n");

  await joinSourceHighlight(read);
  const replay = roots.create();
  await act(() => {
    roots.render(
      <LocalFileContext.Provider
        value={{
          tid: 7,
          baseDir: "/workspace",
          ancestorPaths: [],
          openInFileViewer() {},
        }}
      >
        <Markdown text={quote} />
      </LocalFileContext.Provider>,
      replay,
    );
  });
  expect(replay.querySelector("blockquote table a")?.getAttribute("href")).toBe(
    `${serverEndpoints.liveFile}?tid=7&path=%2Fworkspace%2Fsetup.md`,
  );
  expect(replay.querySelectorAll("blockquote > p > br")).toHaveLength(1);
  expect(
    Array.from(
      replay.querySelectorAll("blockquote > ul > li:first-child > p"),
      (p) => p.textContent,
    ),
  ).toEqual(["First paragraph.", "Second paragraph."]);
});

it("renders a literal footnote reference and labeled definition in Read", async () => {
  const result = await mountResult(
    "Read",
    { file_path: "/workspace/docs/example.md" },
    "1→See [^note].\n2→\n3→[^note]: Footnote text",
  );
  const rendered = result.querySelector(".markdown")!;
  expect([...rendered.querySelectorAll("p")].map((p) => p.textContent)).toEqual(
    ["See [^note].", "[^note]: Footnote text"],
  );
  expect(rendered.querySelector("a")).toBeNull();
  await joinSourceHighlight(result);
});
