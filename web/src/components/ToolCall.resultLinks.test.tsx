// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { ThemeContext } from "../useTheme";
import { LocalFileContext } from "./LocalFileContext";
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
      ),
      root,
    );
  });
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
