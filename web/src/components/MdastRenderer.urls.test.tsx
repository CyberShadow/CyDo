// @vitest-environment jsdom
import type { ComponentChildren } from "preact";
import type { Root } from "mdast";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";
import { MdastRenderer } from "./MdastRenderer";

const roots = ownedRoots();

beforeEach(() => {
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      observe() {}
      disconnect() {}
    },
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
});

async function renderUrl(url: string) {
  const ast: Root = {
    type: "root",
    children: [
      {
        type: "paragraph",
        children: [
          {
            type: "link",
            url,
            children: [{ type: "text", value: "Read more" }],
          },
          { type: "text", value: " " },
          { type: "image", url, alt: "Diagram" },
        ],
      },
    ],
  };
  return renderWithLocalAccess(
    <MdastRenderer
      ast={ast}
      blockRanges={new Map()}
      source=""
      rawHtml={false}
    />,
  );
}

async function renderWithLocalAccess(children: ComponentChildren) {
  const root = roots.create();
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
        {children}
      </LocalFileContext.Provider>,
      root,
    );
  });
  return root;
}

it.each([
  "javascript:alert(1)",
  "JaVaScRiPt:alert(1)",
  " \t\u0001javascript:alert(1)",
  "vbscript:msgbox(1)",
  "VBSCRIPT:msgbox(1)",
  "\n\u0001vbscript:msgbox(1)",
  "data:text/html,example",
  "DaTa:text/html,example",
  " \r\u0001data:text/html,example",
])("renders labels without a link or image for %j", async (url) => {
  const root = await renderUrl(url);

  expect(root.textContent).toBe("Read more Diagram");
  expect(root.querySelector("a, img, button")).toBeNull();
});

it.each([
  "http://example.org/guide",
  "https://example.org/guide",
  "mailto:docs@example.org",
])("preserves the link destination %s", async (url) => {
  const root = await renderUrl(url);
  const link = root.querySelector("a");

  expect(link?.textContent).toBe("Read more");
  expect(link?.getAttribute("href")).toBe(url);
});

it.each([
  "&#106;avascript:blocked",
  "&#x6A;avascript:blocked",
  "javascript&colon;blocked",
])(
  "keeps entity-encoded schemes inert in parsed links and images (%s)",
  async (url) => {
    const root = await renderWithLocalAccess(
      <Markdown text={`[Guide](${url}) ![Photo](${url})`} />,
    );

    expect(root.querySelector(".markdown p")?.textContent).toBe("Guide Photo");
    expect(
      root.querySelector(".markdown a, .markdown img, .local-file-expansion"),
    ).toBeNull();
  },
);

it("decodes the entity that Incremark exposes after stripping its escape", async () => {
  const root = await renderWithLocalAccess(
    <Markdown text={String.raw`[Guide](https://example.org/a\&amp;b)`} />,
  );

  expect(root.querySelector(".markdown a")?.getAttribute("href")).toBe(
    "https://example.org/a&b",
  );
});

it.each([
  [String.raw`./some\\_file.md`, String.raw`some\_file.md`],
  ["./a&amp;amp;b.md", "a&amp;b.md"],
  ["./a&amp;copy;b.md", "a&copy;b.md"],
  ["./a&unknown;b.md", "a&unknown;b.md"],
  [String.raw`<./a\(b\)\<c\> d.md>`, "a(b)<c> d.md"],
])(
  "round trips an inline destination %s through quoted Markdown",
  async (url, file) => {
    const root = await renderWithLocalAccess(
      <Markdown text={`[Guide](${url})`} />,
    );
    const link = root.querySelector(".local-file-link-label");
    const expected = `/_/api/live-file?tid=7&path=${encodeURIComponent(`/workspace/${file}`)}`;
    expect(link?.getAttribute("href")).toBe(expected);

    const quoted = root
      .querySelector(".local-file-link")
      ?.getAttribute("data-markdown");
    expect(quoted).toBeTruthy();
    const reparsed = await renderWithLocalAccess(<Markdown text={quoted!} />);
    expect(
      reparsed.querySelector(".local-file-link-label")?.getAttribute("href"),
    ).toBe(expected);
  },
);

it("decodes character references in autolink destinations like marked (A5)", async () => {
  const root = await renderWithLocalAccess(
    <Markdown text="<https://example.org/?q=a&amp;b>" />,
  );
  expect(root.querySelector(".markdown a")?.getAttribute("href")).toBe(
    "https://example.org/?q=a&b",
  );
});

it("renders a local in-page anchor as inert text", async () => {
  const root = await renderWithLocalAccess(
    <Markdown text="[Jump](#heading)" />,
  );
  expect(root.querySelector(".markdown a")).toBeNull();
  const label = root.querySelector(".local-file-link-inert");
  expect(label?.textContent).toBe("Jump");
  expect(label?.getAttribute("title")).toBe("in-page anchor");
});

it("resolves a fragment against its web page", async () => {
  const root = await renderWithLocalAccess(
    <LocalFileContext.Provider
      value={{ webUrl: new URL("https://example.org/page") }}
    >
      <Markdown text="[Jump](#heading)" />
    </LocalFileContext.Provider>,
  );
  expect(root.querySelector(".markdown a")?.getAttribute("href")).toBe(
    "https://example.org/page#heading",
  );
});

it.each([
  ["https:guide", "https://guide/"],
  ["http:/x", "http://x/"],
])("emits base-independent chat destinations for %s", async (url, expected) => {
  const root = await renderWithLocalAccess(
    <Markdown text={`[Guide](${url})`} />,
  );
  const href = root.querySelector(".markdown a")?.getAttribute("href");
  expect(href).toBe(expected);
  expect(new URL(href!, "https://cydo.example/tasks").origin).not.toBe(
    "https://cydo.example",
  );
});
