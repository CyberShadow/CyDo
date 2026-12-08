// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { ownedRoots } from "../test-support/preactAct";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

async function renderMarkdown(text: string) {
  const root = roots.create();
  await act(() => {
    roots.render(
      <LocalFileContext.Provider
        value={{
          tid: 7,
          baseDir: "/workspace/docs",
          ancestorPaths: [],
          openInFileViewer() {},
        }}
      >
        <Markdown text={text} enableSourceToggle={false} />
      </LocalFileContext.Provider>,
      root,
    );
  });
  return root.querySelector(".markdown")!;
}

it("resolves a reference link relative to the document with a case-insensitive label", async () => {
  const markdown = await renderMarkdown(
    '[Guide][Setup]\n\n[sEtUp]: <./guide.md> "Guide title"',
  );

  const link = markdown.querySelector("a");
  expect(link?.textContent).toBe("Guide");
  expect(link?.title).toBe("Guide title");
  expect(link?.getAttribute("href")).toBe(
    "/_/api/live-file?tid=7&path=%2Fworkspace%2Fdocs%2Fguide.md",
  );
});

it("renders a reference image with its decoded destination and title", async () => {
  const markdown = await renderMarkdown(
    '![Photo][pic]\n\n[pic]: https://example.org/p.png?x=1&amp;y=2 "Photo title"',
  );

  const img = markdown.querySelector("img");
  expect(img?.getAttribute("src")).toBe("https://example.org/p.png?x=1&y=2");
  expect(img?.alt).toBe("Photo");
  expect(img?.title).toBe("Photo title");
});

it("renders undefined references with their literal brackets and labels", async () => {
  const text = "[Missing][Doc] ![Missing photo][] [Shortcut]";
  const markdown = await renderMarkdown(text);

  expect(markdown.textContent).toBe(text);
  expect(markdown.querySelector("a, img")).toBeNull();
});

it("keeps reference links and images with an unsupported scheme inert", async () => {
  const markdown = await renderMarkdown(
    "[Guide][doc] ![Photo][doc]\n\n[doc]: javascript&colon;blocked",
  );

  expect(markdown.textContent).toBe("Guide Photo");
  expect(markdown.querySelector("a, img, .local-file-expansion")).toBeNull();
});

it("keeps reference syntax in image alt text from creating descendants", async () => {
  const markdown = await renderMarkdown(
    "![Photo [Guide] ![Icon][image]](https://example.org/photo.png)\n\n[guide]: https://example.org/guide\n[image]: https://example.org/icon.png",
  );

  const images = [...markdown.querySelectorAll("img")];
  expect(images.map((image) => image.getAttribute("src"))).toEqual([
    "https://example.org/photo.png",
  ]);
  expect(images[0]?.alt).toContain("Guide");
  expect(markdown.querySelector("a")).toBeNull();
});

it.each([
  [String.raw`<./some\\_file\(1\).md>`, String.raw`some\_file(1).md`],
  ["./a&amp;amp;b.md", "a&amp;b.md"],
  [String.raw`./a\&amp;b.md`, "a&amp;b.md"],
])(
  "round trips a definition destination %s through quoted Markdown",
  async (url, file) => {
    const markdown = await renderMarkdown(`[Guide][doc]\n\n[doc]: ${url}`);
    const expected = `/_/api/live-file?tid=7&path=${encodeURIComponent(`/workspace/docs/${file}`)}`;
    expect(markdown.querySelector("a")?.getAttribute("href")).toBe(expected);

    const quoted = markdown
      .querySelector(".local-file-link")
      ?.getAttribute("data-markdown");
    expect(quoted).toBeTruthy();
    const reparsed = await renderMarkdown(quoted!);
    expect(reparsed.querySelector("a")?.getAttribute("href")).toBe(expected);
  },
);

it("keeps the partial angle definition on the local-file path (A1)", async () => {
  const markdown = await renderMarkdown(
    '[Guide][doc]\n\n[doc]: <./user guide.md> "Guide"',
  );
  const link = markdown.querySelector("a");
  expect(link?.textContent).toBe("Guide");
  expect(link?.getAttribute("href")).toBe(
    "/_/api/live-file?tid=7&path=%2Fworkspace%2Fdocs%2F%3C.%2Fuser",
  );
});

it("preserves plain alt syntax in an undefined image reference (A6)", async () => {
  const markdown = await renderMarkdown("![*Photo*][missing]");
  expect(markdown.textContent).toBe("![*Photo*][missing]");
  expect(markdown.querySelector("img, em")).toBeNull();
});

const unsafeDestination = "javascript:blocked";
const unsafeInlines = `[Unsafe link](${unsafeDestination}) ![Unsafe image](${unsafeDestination})`;

it.each([
  ["paragraph", unsafeInlines],
  ["heading", `# ${unsafeInlines}`],
  ["list item", `- ${unsafeInlines}`],
  ["task list item", `- [ ] ${unsafeInlines}`],
  ["table cell", `| Heading |\n| --- |\n| ${unsafeInlines} |`],
  ["blockquote", `> ${unsafeInlines}`],
  ["footnote", `[^note]: ${unsafeInlines}`],
  ["unresolved reference", `[${unsafeInlines}][missing]`],
  [
    "resolved reference",
    `[${unsafeInlines}][doc]\n\n[doc]: https://example.org`,
  ],
])("classifies unsafe links and images in a %s", async (_host, text) => {
  const markdown = await renderMarkdown(text);
  expect(markdown.textContent).toContain("Unsafe link");
  expect(markdown.textContent).toContain("Unsafe image");
  for (const element of markdown.querySelectorAll("[href], [src]")) {
    expect(element.getAttribute("href")).not.toBe(unsafeDestination);
    expect(element.getAttribute("src")).not.toBe(unsafeDestination);
  }
});

it("keeps ß distinct from SS and keeps the first duplicate definition", async () => {
  const markdown = await renderMarkdown(
    "[A][straße] and [B][STRASSE] and ![C][STRASSE]\n\n[STRASSE]: https://example.org/first\n[straße]: https://example.org/sharp-s\n[strasse]: https://example.org/later",
  );
  expect(
    [...markdown.querySelectorAll("a, img")].map(
      (node) => node.getAttribute("href") ?? node.getAttribute("src"),
    ),
  ).toEqual([
    "https://example.org/sharp-s",
    "https://example.org/first",
    "https://example.org/first",
  ]);
});

it.each([false, true])(
  "preserves reference definitions in a quote (partial: %s)",
  async (partial) => {
    const markdown = await renderMarkdown(
      "Before [a][doc] and ![photo][DOC] after.\n\n[doc]: https://example.org/photo.png",
    );
    const paragraph = markdown.querySelector("p")!;
    const range = document.createRange();
    if (partial) {
      range.setStart(paragraph.firstChild!, 7);
      range.setEnd(paragraph.lastChild!, 1);
    } else {
      range.selectNode(paragraph);
    }
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    const source = fragment.textContent;
    expect(source).toBe(
      (partial
        ? "[a][doc] and ![photo][DOC] "
        : "Before [a][doc] and ![photo][DOC] after.") +
        "\n\n[doc]: https://example.org/photo.png",
    );
    const replay = await renderMarkdown(
      source
        .split("\n")
        .map((line) => "> " + line)
        .join("\n"),
    );
    expect(replay.querySelector("a")?.getAttribute("href")).toBe(
      "https://example.org/photo.png",
    );
    expect(replay.querySelector("img")?.getAttribute("src")).toBe(
      "https://example.org/photo.png",
    );
  },
);

it.each([
  ["www.example.com", "www.example.com"],
  ["me@example.com", "me@example.com"],
  ["[x](https://inner.example)", "x"],
])(
  "preserves only the display content of a nested link label %s",
  async (label, expected) => {
    const markdown = await renderMarkdown(
      `Before [${label}][ref] after.\n\n[ref]: https://example.org`,
    );
    const check = (root: Element) => {
      const [outer, ...nested] = root.querySelectorAll("a");
      expect(nested).toHaveLength(0);
      expect(outer?.textContent).toBe(expected);
      expect(outer?.getAttribute("href")).toBe("https://example.org/");
    };
    check(markdown);

    const paragraph = markdown.querySelector("p")!;
    const range = document.createRange();
    range.setStart(paragraph.firstChild!, 7);
    range.setEnd(paragraph.lastChild!, 1);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toBe(
      `[${expected}][ref] \n\n[ref]: https://example.org`,
    );
    check(await renderMarkdown(fragment.textContent));
  },
);

it.each([
  ["[*inner*][ref]", "ref"],
  ["[*inner*][]", "*inner*"],
  ["[*inner*]", "*inner*"],
])(
  "unwraps a defined %s inside an inline link and its quote",
  async (inner, key) => {
    const source = `Before [outer ${inner}](https://outer.example) after.\n\n[${key}]: https://inner.example`;
    const markdown = await renderMarkdown(source);
    expect(markdown.querySelectorAll("a")).toHaveLength(1);
    expect(markdown.querySelector("a")?.textContent).toBe("outer inner");
    expect(markdown.querySelector("a em")?.textContent).toBe("inner");
    const paragraph = markdown.querySelector("p")!;
    const range = document.createRange();
    range.setStart(paragraph.firstChild!, 7);
    range.setEnd(paragraph.lastChild!, 1);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    const replay = await renderMarkdown(fragment.textContent);
    expect(replay.querySelector("a em")?.textContent).toBe("inner");
    expect(replay.querySelector("a")?.textContent).toBe("outer inner");
  },
);

it("leaves an undefined inner reference literal", async () => {
  const markdown = await renderMarkdown(
    "[outer [*inner*][missing]](https://outer.example)",
  );
  expect(markdown.querySelector("a")?.textContent).toBe(
    "outer [inner][missing]",
  );
  expect(markdown.querySelector("a em")?.textContent).toBe("inner");
});

it.each([
  [
    "link",
    "[Label](HTTPS://Example.org/a/../x)",
    "",
    "[Label](HTTPS://Example.org/a/../x)",
  ],
  [
    "image",
    "![Label](HTTPS://Example.org/a/../x)",
    "",
    "![Label](HTTPS://Example.org/a/../x)",
  ],
  [
    "reference link",
    "[Label][doc]",
    "\n\n[doc]: HTTPS://Example.org/a/../x",
    "[doc]: HTTPS://Example.org/a/../x",
  ],
  [
    "reference image",
    "![Label][doc]",
    "\n\n[doc]: HTTPS://Example.org/a/../x",
    "[doc]: HTTPS://Example.org/a/../x",
  ],
  [
    "linked image",
    "[![Label](HTTPS://Example.org/a/../x)](HTTPS://Example.net/a/../y)",
    "",
    "[![Label](HTTPS://Example.org/a/../x)](HTTPS://Example.net/a/../y)",
  ],
])(
  "keeps authored destinations in a partial %s quote",
  async (_kind, inline, definition, expected) => {
    const markdown = await renderMarkdown(
      `Before ${inline} after.${definition}`,
    );
    const paragraph = markdown.querySelector("p")!;
    const destinations = [...paragraph.querySelectorAll("a, img")];
    expect(destinations).not.toHaveLength(0);
    for (const el of destinations) {
      const authored = el.getAttribute("data-markdown-destination");
      expect(authored).toMatch(/^HTTPS:\/\/Example\.(org|net)\/a\/\.\.\//);
      expect(el.getAttribute("href") ?? el.getAttribute("src")).toMatch(
        /^https:\/\/example\.(org|net)\/[xy]$/,
      );
    }

    const range = document.createRange();
    range.setStart(paragraph.firstChild!, 7);
    range.setEnd(paragraph.lastChild!, 1);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toContain(expected);
    expect(fragment.textContent).not.toContain("https://example.org/x");
  },
);
