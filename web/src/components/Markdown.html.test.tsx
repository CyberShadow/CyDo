// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

vi.mock("mermaid", () => ({
  default: {
    initialize: vi.fn(),
    render: vi.fn().mockResolvedValue({ svg: "<svg />" }),
  },
}));

const roots = ownedRoots();
afterEach(() => vi.unstubAllGlobals());
const fileAccess = {
  tid: 7,
  baseDir: "/workspace",
  ancestorPaths: [],
  openInFileViewer() {},
};
const reproducer = `- Install CyDo.

  <details>
  <summary>Details</summary>

  Download \`cydo-linux-x64.tar.gz\` from [GitHub Releases](https://github.com/CyberShadow/CyDo/releases).

  </details>

- Next entry.`;

function show(
  root: HTMLDivElement,
  text: string,
  { documentMode = true, localFiles = false } = {},
) {
  return act(() => {
    roots.render(
      withTaskLinks(
        <LocalFileContext.Provider value={localFiles ? fileAccess : null}>
          <Markdown
            text={text}
            documentMode={documentMode}
            enableSourceToggle={false}
          />
        </LocalFileContext.Provider>,
      ),
      root,
    );
  });
}

function quoteRange(range: Range) {
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  return fragment.textContent;
}

function quoteElement(element: Element) {
  const range = document.createRange();
  range.selectNode(element);
  return quoteRange(range);
}

it("renders Markdown inside a list item's details as a paragraph", async () => {
  const root = roots.create();
  await show(root, reproducer);

  const item = root.querySelector(".markdown li")!;
  expect(item.querySelector("pre")).toBeNull();
  expect(item.querySelector("li > details > summary")?.textContent).toBe(
    "Details",
  );
  const paragraph = item.querySelector("li > details > p")!;
  expect(paragraph.textContent).toBe(
    "Download cydo-linux-x64.tar.gz from GitHub Releases.",
  );
  expect(paragraph.querySelector("code")?.textContent).toBe(
    "cydo-linux-x64.tar.gz",
  );
  expect(paragraph.querySelector("a")?.getAttribute("href")).toBe(
    "https://github.com/CyberShadow/CyDo/releases",
  );
});

it("marks default-open Markdown disclosures for message height tracking", async () => {
  const root = roots.create();
  await show(
    root,
    "<details open><summary>Open</summary>Body</details>\n\n" +
      "<details data-message-default-open><summary>Closed</summary>Body</details>",
  );

  const [open, closed] = [...root.querySelectorAll("details")];
  expect(open?.open).toBe(true);
  expect(open?.hasAttribute("data-message-default-open")).toBe(true);
  expect(closed?.open).toBe(false);
  expect(closed?.hasAttribute("data-message-default-open")).toBe(false);
});

it("renders a release-note disclosure inside its list item", async () => {
  const root = roots.create();
  await show(
    root,
    `- Use Claude Code auto mode with CyDo permission policies.

  <details>
  <summary>Details</summary>

  Set \`permissions.auto_mode\` to enable the Claude classifier. CyDo applies the policy to every tool call and shows who blocked a refused call. Calls the classifier denies can offer an Approve & retry action.

  </details>
- See whether Claude background jobs are running, completed, failed, or stopped on their Task started rows.`,
  );

  expect(root.querySelector("li > details > summary")?.textContent).toBe(
    "Details",
  );
  expect(root.querySelector("li > details > p code")?.textContent).toBe(
    "permissions.auto_mode",
  );
  expect(root.querySelector("li pre")).toBeNull();
});

it("renders Markdown blocks and hosted links inside a top-level disclosure", async () => {
  const root = roots.create();
  await show(
    root,
    [
      "<details>\n<summary>Build</summary>",
      "## Steps",
      "~~~\nmake check\n~~~",
      "~~~mermaid\ngraph TD; A-->B\n~~~",
      '[Notes](./notes.txt) and <a href="/task/7">related task</a>',
      "</details>",
    ].join("\n\n"),
    { localFiles: true },
  );

  expect(root.querySelector("details > h2")?.textContent).toBe("Steps");
  expect(root.querySelector("details > .code-pre-wrap code")?.textContent).toBe(
    "make check\n",
  );
  expect(
    root.querySelector("details .local-file-link-label")?.textContent,
  ).toBe("Notes");
  expect(
    root
      .querySelector("details .markdown-task-reference a")
      ?.getAttribute("href"),
  ).toBe("/task/7");
  await actPoll({
    description: "a rendered Mermaid diagram inside the disclosure",
    ready: () => root.querySelector("details .mermaid-diagram svg") !== null,
  });
});

it("renders inline tags and hides comments", async () => {
  const root = roots.create();
  await show(
    root,
    "Press <kbd>Ctrl</kbd><br> x **<sup>2</sup>** <!-- hidden -->",
  );

  const paragraph = root.querySelector(".markdown p")!;
  expect(paragraph.querySelector("kbd")?.textContent).toBe("Ctrl");
  expect(paragraph.querySelector("br")).not.toBeNull();
  expect(paragraph.querySelector("strong sup")?.textContent).toBe("2");
  expect(paragraph.textContent).toBe("Press Ctrl x 2 ");
  expect(paragraph.innerHTML).not.toContain("hidden");
});

it("decodes character references in raw HTML text once", async () => {
  const root = roots.create();
  await show(root, "<div>&amp;amp; &lt;b&gt;</div>");

  expect(root.querySelector(".markdown > div")?.textContent).toBe("&amp; <b>");
  expect(root.querySelector(".markdown b")).toBeNull();
});

it("wraps a Markdown paragraph in an aligned div", async () => {
  const root = roots.create();
  await show(root, '<div align="center">\n\n**Centered**\n\n</div>');

  expect(
    root.querySelector('div[align="center"] > p > strong')?.textContent,
  ).toBe("Centered");
});

it("keeps a Markdown paragraph separate from an aligned HTML paragraph", async () => {
  const root = roots.create();
  await show(root, '<p align="center">\n\nBody\n\n</p>');

  expect(
    Array.from(root.querySelectorAll(".markdown > p"), (p) => [
      p.getAttribute("align"),
      p.textContent.trim(),
    ]),
  ).toEqual([
    ["center", ""],
    [null, "Body"],
    [null, ""],
  ]);
});

const badge =
  '<p align="center"><a href="https://x"><img src="./logo.png" alt="Logo" width="64"></a></p>';

it.each([true, false])(
  "hosts a linked README image with file access=%s",
  async (localFiles) => {
    // The preview panel exists before its viewport observer requests the file.
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        observe() {}
        disconnect() {}
      },
    );
    const root = roots.create();
    await show(root, badge, { localFiles });

    const link = root.querySelector('p[align="center"] > a');
    expect(link?.getAttribute("href")).toBe("https://x/");
    expect(link?.getAttribute("target")).toBe("_blank");
    if (localFiles) {
      expect(link?.querySelector(".local-file-link-label")?.textContent).toBe(
        "Logo",
      );
      expect(
        root
          .querySelector(".local-file-expansion figcaption")
          ?.getAttribute("title"),
      ).toBe("/workspace/logo.png");
    } else {
      expect(
        link?.querySelector("span.local-file-link-inert")?.textContent,
      ).toBe("Logo");
      expect(root.querySelector(".local-file-expansion")).toBeNull();
    }
  },
);

it("leaves Markdown markers literal inside a single HTML block", async () => {
  const root = roots.create();
  await show(root, "<details><summary>x</summary>**y**</details>");

  const details = root.querySelector("details")!;
  expect(details.querySelector("summary")?.textContent).toBe("x");
  expect(details.textContent).toBe("x**y**");
});

it("sanitizes document HTML and applies Markdown URL policy", async () => {
  const root = roots.create();
  await show(
    root,
    '<div id="x" style="color:red" onclick="x"><img src="https://example.org/logo.png" width="64" onerror="x"><a href="javascript:alert(1)">Unsafe link</a><script>hidden script</script><iframe>hidden frame</iframe><svg><text>hidden vector</text></svg></div>',
  );

  const markdown = root.querySelector(".markdown")!;
  expect(
    markdown.querySelector(
      "[onerror], [onclick], [style], [id], script, iframe, svg",
    ),
  ).toBeNull();
  expect(markdown.querySelector("img")?.getAttribute("width")).toBe("64");
  expect(markdown.querySelector("a[href]")).toBeNull();
  expect(markdown.textContent).toBe("Unsafe link");
});

it("quotes a whole disclosure or its inner paragraph using original source", async () => {
  const root = roots.create();
  const body = "Keep __this__ wording.";
  const disclosure = `<details>\n<summary>S</summary>\n\n${body}\n\n</details>`;
  await show(root, `Before.\n\n${disclosure}\n\nAfter.`);

  const details = root.querySelector("details")!;
  const paragraph = details.querySelector("p")!;
  expect(details.getAttribute("data-markdown")).toBe(disclosure);
  expect(paragraph.getAttribute("data-markdown")).toBe(body);

  for (const [element, source] of [
    [details, disclosure],
    [paragraph, body],
  ] as const) {
    const range = document.createRange();
    range.selectNode(element);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toBe(source);
  }
});

it("shows raw block and inline HTML as literal prose in chat", async () => {
  const root = roots.create();
  await show(root, reproducer + '\n\nPress <kbd title="x &amp;">Ctrl</kbd>.', {
    documentMode: false,
  });

  expect(root.querySelector("details, kbd, pre")).toBeNull();
  const item = root.querySelector(".markdown li")!;
  expect(
    Array.from(
      item.querySelectorAll("p.markdown-html-source"),
      (p) => p.textContent,
    ),
  ).toEqual(["<details>\n<summary>Details</summary>", "</details>"]);
  expect(
    item.querySelector("p:not(.markdown-html-source) > code")?.textContent,
  ).toBe("cydo-linux-x64.tar.gz");
  expect(root.querySelector(".markdown > p:last-child")?.textContent).toBe(
    'Press <kbd title="x &amp;">Ctrl</kbd>.',
  );
});

it.each([
  {
    context: "top level",
    source: "<details>\n<summary>S</summary>\n\nbody",
    append: "\n\n</details>\n\nafter",
    after: ".markdown > p",
  },
  {
    context: "inside a list item",
    source: "- First\n\n  <details>\n  <summary>S</summary>\n\n  body",
    append: "\n\n  </details>\n\n  after",
    after: ".markdown li > p:last-child",
  },
])(
  "preserves an open disclosure $context as its closing tag streams in",
  async ({ source, append, after }) => {
    const root = roots.create();
    await show(root, source);
    const details = root.querySelector("details")!;
    expect(details.querySelector("p")?.textContent).toBe("body");
    details.open = true;

    await show(root, source + append);
    expect(root.querySelector("details")).toBe(details);
    expect(details.isConnected).toBe(true);
    expect(details.open).toBe(true);
    expect(root.querySelector(after)?.textContent).toBe("after");
  },
);

it("renders a partial opening tag as text", async () => {
  const root = roots.create();
  await show(root, "<deta");
  expect(root.querySelector(".markdown p")?.textContent).toBe("<deta");
});

it("retains the definition when quoting a reference with HTML in its label", async () => {
  const root = roots.create();
  const definition = "[guide]: https://example.org/guide";
  await show(
    root,
    `Before [Press <kbd>Ctrl</kbd>][guide] after.\n\n${definition}`,
  );

  expect(root.querySelector("a > kbd")?.textContent).toBe("Ctrl");
  const quote = quoteElement(root.querySelector("[data-markdown-definition]")!);
  expect(quote).toBe(`[Press <kbd>Ctrl</kbd>][guide]\n\n${definition}`);
  await show(root, quote);
  expect(root.querySelector("a > kbd")?.textContent).toBe("Ctrl");
});

it.each([
  [
    "details",
    "<details><summary>First</summary>First body</details>",
    "<details><summary>Second</summary>Second body</details>",
  ],
  ["div", "<div>First body</div>", "<div>Second body</div>"],
])(
  "quotes adjacent %s from a single HTML block exactly once",
  async (tag, first, second) => {
    const root = roots.create();
    const source = `${first}\n${second}`;
    await show(root, source);
    const [firstElement, secondElement] = root.querySelectorAll(
      `.markdown > ${tag}`,
    );
    expect(firstElement?.getAttribute("data-markdown")).toBe(first);
    expect(secondElement?.getAttribute("data-markdown")).toBe(second);

    for (const [start, end, expected] of [
      [firstElement!, firstElement!, first],
      [secondElement!, secondElement!, second],
      [firstElement!, secondElement!, source],
    ] as const) {
      const range = document.createRange();
      range.setStartBefore(start);
      range.setEndAfter(end);
      const fragment = extractFragment(range, "");
      insertMarkdownSyntax(fragment);
      expect(fragment.textContent).toBe(expected);
    }
  },
);

it.each([
  ["<b>\n<div>x</b>y</div>", ["x", "y"]],
  ["<table>fostered<tr><td>cell</td></tr></table>", ["fostered", "cell"]],
])(
  "falls back to rendered quotes for intersecting extents in %s",
  async (source, words) => {
    const root = roots.create();
    await show(root, source);
    const markdown = root.querySelector(".markdown")!;
    expect(markdown.querySelector("[data-markdown]")).toBeNull();
    const range = document.createRange();
    range.selectNodeContents(markdown);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    for (const word of words) {
      expect(fragment.textContent.split(word)).toHaveLength(2);
    }
  },
);

it.each(["<!--comment-->\n ", "<pre>body</pre>\n "])(
  "renders an HTML block followed by a single space at EOF (%j)",
  async (source) => {
    const root = roots.create();
    await show(root, source);
    if (source.startsWith("<pre>")) {
      expect(root.querySelector("pre")?.getAttribute("data-markdown")).toBe(
        "<pre>body</pre>",
      );
    } else {
      expect(root.querySelector(".markdown")?.textContent.trim()).toBe("");
    }
  },
);

it("keeps rendering a streamed list disclosure followed by a comment and indentation", async () => {
  const root = roots.create();
  const disclosure =
    "- First\n\n  <details>\n  <summary>S</summary>\n\n  body\n\n  </details>";
  await show(root, disclosure);
  const comment = disclosure + "\n\n<!--comment-->\n";
  await show(root, comment);
  await show(root, comment + " ");
  expect(root.querySelector("li details p")?.textContent).toBe("body");
  expect(root.querySelector(".markdown")?.textContent).not.toContain("comment");
});

it("renders every prefix of a document mixing comments, pre and disclosures", async () => {
  const root = roots.create();
  const pre = "  <pre>body\u00a0with spacing</pre>";
  const source = `<!--comment-->\n\n${pre}\n\n<details>\n<summary>S</summary>\n\nBody.\n\n</details>\n\n<!--end-->\n `;
  for (let end = 1; end <= source.length; end++) {
    await show(root, source.slice(0, end));
  }
  expect(root.querySelector("pre")?.getAttribute("data-markdown")).toBe(
    pre.trimStart(),
  );
  expect(root.querySelector("details p")?.textContent).toBe("Body.");
});

it.each([
  ["./notes.md", false, ".local-file-link-inert"],
  ["./notes.md", true, ".local-file-link"],
  ["/task/7", false, ".markdown-task-reference"],
] as const)(
  "suppresses the quote annotation of fostered %s (file access %s)",
  async (href, localFiles, selector) => {
    const root = roots.create();
    await show(
      root,
      `<table><a href="${href}">Notes</a><tr><td>Cell</td></tr></table>`,
      { localFiles },
    );
    const link = root.querySelector(selector);
    expect(link?.textContent).toContain("Notes");
    expect(link?.hasAttribute("data-markdown")).toBe(false);
    expect(root.querySelector("table")?.hasAttribute("data-markdown")).toBe(
      false,
    );
  },
);

it("preserves allowlisted attributes on mapped anchors and images", async () => {
  const root = roots.create();
  await show(
    root,
    '<div><a href="https://example.org" align="left" dir="rtl" lang="ar" title="Link">Notes</a><img src="https://example.org/image.png" align="left" dir="rtl" lang="ar" title="Image" alt="Logo" width="64" height="32"></div>',
  );
  const anchor = root.querySelector("a");
  const image = root.querySelector("img");
  for (const el of [anchor, image]) {
    expect(el?.getAttribute("align")).toBe("left");
    expect(el?.getAttribute("dir")).toBe("rtl");
    expect(el?.getAttribute("lang")).toBe("ar");
  }
  expect(anchor?.title).toBe("Link");
  expect(image?.title).toBe("Image");
  expect(image?.alt).toBe("Logo");
  expect(image?.getAttribute("width")).toBe("64");
  expect(image?.getAttribute("height")).toBe("32");
});

const disclosureBlock =
  "<details>\n<summary>Summary</summary>\n\n**body**\n\n</details>";
const blocks = [
  "<!--hidden-->",
  "<pre>A &amp; B</pre>",
  "<script>hidden</script>",
  "<style>hidden</style>",
  "<textarea>hidden</textarea>",
  "<?instruction?>",
  "<!DOCTYPE html>",
  "<![CDATA[Some text]]>",
  "<div align='right'>Z</div>",
  "<kbd>key</kbd>",
  disclosureBlock,
];
const endings = [
  "",
  "\n ",
  "\n  ",
  "\n   ",
  "\n\t",
  "\n\u00a0",
  "\n\u200b",
  "\n\u202f",
  "\n\n  ",
  " \t \n",
  "\r\n  ",
];
const corpus = blocks.flatMap((b) => [
  ...endings.map((ending) => b + ending),
  ...[" ", "  ", "   ", "\t"].map(
    (indent) =>
      b
        .split("\n")
        .map((l) => indent + l)
        .join("\n") + "\n\n",
  ),
  "lead\r\n\r\n" + b.replaceAll("\n", "\r\n") + "\r\n\r\ntrail",
  "> " + b.replaceAll("\n", "\n> ") + "\n\n  ",
  "- before\n\n  " + b.replaceAll("\n", "\n  ") + "\n\n  after",
]);
corpus.push(
  blocks.join("\n\n") +
    "\n\n| k | v |\n|---|---|\n| <kbd>k</kbd> | v |\n\n~~~html\n<div>\n~~~\n\n",
  "\ufeff<div>A</div>\n\n<pre>B</pre>",
  "<div>\u0000one😃</div>\n\n<pre>two</pre>",
);

let seed = 48174;
const pick = (parts: string[]) => {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  return parts[(seed >>> 12) % parts.length]!;
};
const seededDocuments: string[] = [];
for (let n = 0; n < 220; n++) {
  const tokens = [
    ...blocks,
    "<div>",
    "</div>",
    "<b>",
    "</b>",
    "<hr>",
    "<table>",
    "</table>",
    "- list",
    "    more",
    "> quote",
    "**body**",
    "[foo]: /task/7",
    "[^f]: Footnote",
    "[^f]",
    "paragraph",
    "| a |",
    "| - |",
    "---",
    "~~~",
    "    a",
    "x\t",
    "<!--",
    "  ",
  ];
  seededDocuments.push(
    Array.from(
      { length: 7 },
      () =>
        pick(["", " ", "  ", "   "]) +
        pick(tokens) +
        pick(["\n", "\n\n", "\r\n", "\r\n\r\n"]),
    ).join(""),
  );
}

const boundaryCases = [
  ":::note\ntext\n:::\n<div>x</div>",
  ":::note\n<div>x</div>\n:::\n<div>y</div>",
  "## Header\n\t\n<!-- body -->\n  ",
  "\t \t <div>code</div>\n\n<pre>x</pre>",
  "[^n]: note\n\n  continuation\n\n<kbd>x</kbd>",
  "[ref]: https://example.org/bar\n<!--x-->\n\t",
  "[^n]: note\n\n<details>\n\n[ref]: https://example.org\n\n</details>",
  "<div>head\n\tleft\n \t right\n</div>\n\n<pre>tail</pre>",
];
corpus.push(...seededDocuments, ...boundaryCases);

const streamedCorpus = [
  ...boundaryCases,
  disclosureBlock,
  disclosureBlock.replaceAll("\n", "\r\n"),
  disclosureBlock.replace("\n\n**body**", "\r\n\n**body**"),
  disclosureBlock.slice(0, -"</details>".length),
  "- before\n\n  " + disclosureBlock.replaceAll("\n", "\n  ") + "\n\n  after",
  "> " + disclosureBlock.replaceAll("\n", "\n> "),
  "<!--hidden-->\n\n<pre>A &amp; B</pre>\n\n<script>hidden</script>\n ",
  ...seededDocuments.slice(0, 5),
];

it.each([
  ...corpus.map((sample, index) => ({ stream: false, index, sample })),
  ...streamedCorpus.map((sample, index) => ({ stream: true, index, sample })),
])(
  "renders every prefix of corpus document $index (streaming $stream)",
  ({ stream, sample }) => {
    const failures = new Map<string, string>();
    void act(() => {
      const host = document.createElement("div");
      try {
        for (let end = 1; end <= sample.length; end++) {
          const prefix = sample.slice(0, end);
          try {
            render(
              withTaskLinks(
                <Markdown
                  text={prefix}
                  documentMode
                  enableSourceToggle={false}
                />,
              ),
              host,
            );
          } catch (error) {
            failures.set(JSON.stringify({ stream, prefix }), String(error));
            break;
          }
          if (!stream) render(null, host);
        }
      } finally {
        render(null, host);
      }
    });
    expect(failures.size, JSON.stringify([...failures].slice(0, 5))).toBe(0);
  },
);

function expectExactRootAnnotations(markdown: Element, source: string) {
  const normalized = source.replace(/\r\n?/g, "\n");
  for (const child of markdown.children) {
    const annotation = child.getAttribute("data-markdown");
    if (annotation)
      expect(normalized, JSON.stringify(source)).toContain(annotation);
  }
}

it("annotates direct children with exact normalized corpus slices", async () => {
  const root = roots.create();
  for (const source of corpus) {
    await show(root, source);
    expectExactRootAnnotations(root.querySelector(".markdown")!, source);
  }
});

it("quotes consecutive HTML elements on one line with their original spacing", async () => {
  const root = roots.create();
  const first = "<div>First</div>";
  const second = "<div>Second</div>";
  const source = first + "  " + second;
  await show(root, source);
  const [firstElement, secondElement] =
    root.querySelectorAll(".markdown > div");
  expect(firstElement?.getAttribute("data-markdown")).toBe(first);
  expect(secondElement?.getAttribute("data-markdown")).toBe(second);

  const range = document.createRange();
  range.setStartBefore(firstElement!);
  range.setEndAfter(secondElement!);
  expect(quoteRange(range)).toBe(source);
});

it.each(["<div>x</div>", "text"])(
  "annotates HTML following a directive containing %s",
  async (body) => {
    const root = roots.create();
    const html = "<div>y</div>";
    await show(root, `:::note\n${body}\n:::\n${html}`);
    const region = root.querySelector(".markdown > div:last-child")!;
    expect(region.textContent).toBe("y");
    expect(region.getAttribute("data-markdown")).toBe(html);
    expect(quoteElement(region)).toBe(html);
  },
);

it("quotes disclosures and adjacent paragraphs with normalized LF endings", async () => {
  const root = roots.create();
  const details = "<details>\n<summary>S</summary>\n\nbody\n\n</details>";
  const paragraph = "Before\n**paragraph**.";
  await show(root, `${paragraph}\n\n${details}`.replaceAll("\n", "\r\n"));

  for (const [selector, source] of [
    [".markdown > p", paragraph],
    [".markdown > details", details],
  ] as const) {
    const element = root.querySelector(selector)!;
    expect(element.getAttribute("data-markdown")).toBe(source);
    expect(quoteElement(element)).toBe(source);
  }
});

const fosteredLocal =
  '<table><a href="./notes.md">Notes</a><tr><td>Cell</td></tr></table>';
const fosteredParagraph =
  "<table>\n\n<div>\n\nSee [r][d], [^n] and <kbd>K</kbd>.\n\n</div>\n\n<tr><td>Cell</td></tr></table>\n\n[d]: ./d.md\n\n[^n]: x";

it.each([
  {
    name: "misnested HTML",
    source: "<b>\n<div>x</b>y</div>",
    selector: ".markdown > div",
    words: ["x", "y"],
  },
  {
    name: "inert local link",
    source: fosteredLocal,
    selector: ".local-file-link-inert",
    words: ["Notes", "Cell"],
  },
  {
    name: "active local link",
    source: fosteredLocal,
    localFiles: true,
    selector: ".local-file-link-label",
    words: ["Notes", "Cell"],
  },
  {
    name: "nested task chip",
    source:
      "<table><div><a href='/task/7'>Note</a></div><tr><td>Cell</td></tr></table>",
    selector: ".markdown > div .markdown-task-reference",
    words: ["Note", "[Task #7", "Cell"],
  },
  {
    name: "nested local image",
    source:
      "<table><div><img src='./notes.png' alt='Note'></div><tr><td>Cell</td></tr></table>",
    selector: ".markdown > div .local-file-link-inert",
    words: ["Note", "Cell"],
  },
  {
    name: "nested Markdown paragraph",
    source: fosteredParagraph,
    selector: ".markdown > div > p",
    words: ["See", "r", String.raw`\[^n\]`, "and", "K", "Cell"],
  },
])(
  "suppresses provenance throughout an overlap group with a $name",
  async ({ source, localFiles, selector, words }) => {
    const root = roots.create();
    await show(root, source, { localFiles });
    const markdown = root.querySelector(".markdown")!;
    const fostered = markdown.querySelector(selector)!;
    expect(fostered).not.toBeNull();
    if (source === fosteredParagraph) {
      expect(
        [...fostered.querySelectorAll("span")].some(
          (span) => span.textContent === "[^n]",
        ),
      ).toBe(true);
      expect(fostered.querySelector("kbd")?.textContent).toBe("K");
    }
    if (source.startsWith("<table>")) {
      expect(
        markdown.querySelector("table")?.getAttribute("data-markdown"),
      ).toBeNull();
    }
    const provenance =
      '[data-markdown]:not([data-markdown=""]), [data-markdown-definition]';
    const members =
      source === fosteredParagraph
        ? [fostered.parentElement!, markdown.querySelector("table")!]
        : markdown.querySelectorAll(":scope > :is(b, div, span, table)");
    for (const member of members) {
      expect(member.matches(provenance)).toBe(false);
      expect(member.querySelector(provenance)).toBeNull();
    }
    if (localFiles) {
      expect(
        markdown
          .querySelector(".local-file-link-controls")
          ?.getAttribute("data-markdown"),
      ).toBe("");
      expect(fostered.getAttribute("data-markdown-destination")).toBe(
        "./notes.md",
      );
    }
    const range = document.createRange();
    range.selectNodeContents(markdown);
    const quote = quoteRange(range);
    for (const word of words) {
      expect(quote.split(word), quote).toHaveLength(2);
    }
  },
);

it.each([
  ["external link", "https://example.org/guide", "a", false],
  ["active file link", "./guide.md", ".local-file-link", true],
  ["inert file link", "./guide.md", ".local-file-link-inert", false],
  ["task chip", "/task/7", ".markdown-task-reference", false],
] as const)(
  "round trips inline HTML when quoting a link (%s)",
  async (kind, destination, selector, localFiles) => {
    const root = roots.create();
    const source = `[Press <kbd>Ctrl</kbd>](${destination})`;
    await show(root, `Before ${source} after.`, { localFiles });
    const link = root.querySelector(selector)!;
    expect(link.querySelector("kbd")?.textContent).toBe("Ctrl");
    if (kind !== "external link") {
      expect(link.getAttribute("data-markdown")).toBe(source);
    }
    const quote = quoteElement(link);
    expect(quote).toBe(source);
    const replay = roots.create();
    await show(replay, quote, { localFiles });
    expect(
      replay.querySelector(selector)?.querySelector("kbd")?.textContent,
    ).toBe("Ctrl");
  },
);

it("annotates a chat file link with its verbatim raw HTML label", async () => {
  const root = roots.create();
  const source = "[Press <kbd>Ctrl</kbd>](./guide.md)";
  await show(root, source, { documentMode: false });
  expect(
    root.querySelector(".local-file-link-inert")?.getAttribute("data-markdown"),
  ).toBe(source);
});

it("serializes a boolean HTML attribute and void tag in a file link label", async () => {
  const root = roots.create();
  await show(
    root,
    'Before [<details open="">A<br/>B</details>](./guide.md) after.',
  );
  const link = root.querySelector(".local-file-link-inert")!;
  expect(link.querySelector("details[open] > br")).not.toBeNull();
  expect(quoteElement(link)).toBe(
    "[<details open>A<br>B</details>](./guide.md)",
  );
});

it.each([
  ["external link", "https://example.org/guide", "a"],
  ["local-file link", "./guide.md", ".local-file-link-inert"],
  ["task chip", "/task/7", ".markdown-task-reference"],
] as const)(
  "round trips mapped image attributes in a %s quote",
  async (_kind, destination, selector) => {
    const root = roots.create();
    await show(
      root,
      `Before [<img src='https://example.org/logo.png' alt='Logo' width='64' height='32' align='left' dir='rtl' lang='ar' onerror='bad()'>](${destination}) after.`,
    );

    const quote = quoteElement(root.querySelector(selector)!);
    expect(quote).not.toContain("onerror");

    const replay = roots.create();
    await show(replay, quote);
    const link = replay.querySelector(selector)!;
    const image = link.querySelector("img");
    expect(image?.getAttribute("src")).toBe("https://example.org/logo.png");
    expect(image?.getAttribute("alt")).toBe("Logo");
    expect(image?.getAttribute("width")).toBe("64");
    expect(image?.getAttribute("height")).toBe("32");
    expect(image?.getAttribute("align")).toBe("left");
    expect(image?.getAttribute("dir")).toBe("rtl");
    expect(image?.getAttribute("lang")).toBe("ar");
    expect(quoteElement(link)).toBe(quote);
  },
);

it("uses Markdown image syntax in a canonical quote when the image has no extra attributes", async () => {
  const root = roots.create();
  await show(
    root,
    "Before [<img src='https://example.org/logo.png' alt='Logo' title='Brand'>](./guide.md) after.",
  );

  expect(quoteElement(root.querySelector(".local-file-link-inert")!)).toBe(
    '[![Logo](https://example.org/logo.png "Brand")](./guide.md)',
  );
});

it("retains the canonical quote of a direct local image on replay", async () => {
  const root = roots.create();
  await show(root, "Before <img src='./logo.png' alt='Logo' lang='ar'> after.");

  const selector = ".local-file-link-inert";
  const quote = quoteElement(root.querySelector(selector)!);
  const template = document.createElement("template");
  template.innerHTML = quote;
  const image = template.content.querySelector("img");
  expect(image?.getAttribute("src")).toBe("./logo.png");
  expect(image?.getAttribute("alt")).toBe("Logo");
  expect(image?.getAttribute("lang")).toBe("ar");

  const replay = roots.create();
  await show(replay, quote);
  expect(quoteElement(replay.querySelector(selector)!)).toBe(quote);
});

it.each([
  ["align", "left"],
  ["dir", "rtl"],
  ["lang", "ar"],
  ["width", "32"],
  ["height", "16"],
])(
  "quotes an external link image with only %s as extra metadata",
  async (name, value) => {
    const root = roots.create();
    const link = `[<img src="https://example.org/logo.png" alt="Logo" ${name}="${value}">](https://example.org/guide)`;
    await show(root, `Before ${link} after.`);
    const quote = quoteElement(root.querySelector("a")!);
    expect(quote).toBe(link);

    const replay = roots.create();
    await show(replay, quote);
    expect(replay.querySelector("a img")?.getAttribute(name)).toBe(value);
  },
);

it("retains allowlisted attributes when quoting part of a paragraph around an image", async () => {
  const root = roots.create();
  await show(
    root,
    "Before keep <img src='https://example.org/logo.png' alt='Logo' align='left' dir='rtl' lang='ar'> after.",
  );

  const paragraph = root.querySelector(".markdown > p")!;
  const image = paragraph.querySelector("img")!;
  const range = document.createRange();
  range.setStart(paragraph.firstChild!, "Before ".length);
  range.setEndAfter(image);
  const quote = quoteRange(range);

  const replay = roots.create();
  await show(replay, quote);
  expect(replay.querySelector(".markdown")?.textContent.trim()).toBe("keep");
  const quotedImage = replay.querySelector("img");
  expect(quotedImage?.getAttribute("src")).toBe("https://example.org/logo.png");
  expect(quotedImage?.getAttribute("alt")).toBe("Logo");
  expect(quotedImage?.getAttribute("align")).toBe("left");
  expect(quotedImage?.getAttribute("dir")).toBe("rtl");
  expect(quotedImage?.getAttribute("lang")).toBe("ar");
});

it.each([
  "<svg><text>hidden</text></svg>",
  "<svg>**hidden**</svg>",
  "<math><mi>hidden</mi></math>",
  "<math><mi>**hidden**</mi></math>",
])("drops inline foreign content after a text prefix (%s)", async (foreign) => {
  const root = roots.create();
  await show(root, `Prefix ${foreign} suffix`);

  const paragraph = root.querySelector(".markdown > p");
  expect(paragraph?.textContent).toBe("Prefix  suffix");
  expect(paragraph?.querySelector("svg, math, strong")).toBeNull();
});
