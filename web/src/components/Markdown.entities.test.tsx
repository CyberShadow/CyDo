// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

const roots = ownedRoots();

async function show(text: string) {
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
        <Markdown text={text} enableSourceToggle={false} />
      </LocalFileContext.Provider>,
      root,
    );
  });
  return root.querySelector(".markdown")!;
}

it("decodes prose entities once", async () => {
  const markdown = await show("a &amp; b &copy; &amp;amp;");
  expect(markdown.textContent).toBe("a & b © &amp;");
});

it.each([
  '![a &copy;](https://example.org/photo.png "t &amp;amp;")',
  '![a &copy;][pic]\n\n[pic]: https://example.org/photo.png "t &amp;amp;"',
])("decodes image alt and title entities for %s", async (source) => {
  const image = (await show(source)).querySelector("img");
  expect(image?.alt).toBe("a ©");
  expect(image?.title).toBe("t &amp;");
});

it("preserves entities in code spans, code blocks and block HTML", async () => {
  const markdown = await show(
    "`&amp;`\n\n```text\n&amp;\n```\n\n<div>&amp;</div>",
  );
  expect(markdown.querySelector("p code")?.textContent).toBe("&amp;");
  expect(markdown.querySelector("pre.language-text code")?.textContent).toBe(
    "&amp;\n",
  );
  expect(markdown.querySelector("pre.html-raw code")?.textContent).toBe(
    "<div>&amp;</div>",
  );
});

it("decodes entities in inline tags that Incremark emits as text (A9)", async () => {
  const markdown = await show('before <u title="x &amp;">after</u>');
  expect(markdown.textContent).toBe('before <u title="x &">after</u>');
  expect(markdown.querySelector("u")).toBeNull();
});

it("round trips a local-link annotation with literal entities in label and title", async () => {
  const markdown = await show('[a &amp;amp; b](./note.md "t &amp;amp;")');
  const source = markdown
    .querySelector(".local-file-link")
    ?.getAttribute("data-markdown");
  expect(source).toBe('[a &amp;amp; b](./note.md "t &amp;amp;")');
  const reparsed = await show(source!);
  const link = reparsed.querySelector("a");
  expect(link?.textContent).toBe("a &amp; b");
  expect(link?.title).toBe("t &amp;");
});

it("preserves literal entities in a partial prose quote", async () => {
  const markdown = await show("Before a &amp;amp; b after.");
  const text = markdown.querySelector("p")!.firstChild as Text;
  const range = document.createRange();
  range.setStart(text, 7);
  range.setEnd(text, 16);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toBe("a &amp;amp; b");
  expect((await show(fragment.textContent)).textContent).toBe("a &amp; b");
});

it.each([
  String.raw`![a \* \\_ &amp;](https://example.org/photo.png)`,
  String.raw`![a \* \\_ &amp;][pic]` +
    "\n\n[pic]: https://example.org/photo.png",
])("decodes raw image alt escapes and entities once for %s", async (source) => {
  const image = (await show(source)).querySelector("img");
  expect(image?.alt).toBe(String.raw`a * \_ &`);
});

it("decodes escapes and entities in definition titles once", async () => {
  const source =
    "[a][doc]\n\n" + String.raw`[doc]: https://example.org "t \* \\_ &amp;"`;
  expect((await show(source)).querySelector("a")?.title).toBe(
    String.raw`t * \_ &`,
  );
});

it("preserves the parser's inline title escapes", async () => {
  const source = String.raw`[a](https://example.org "t \\_ &amp;")`;
  expect((await show(source)).querySelector("a")?.title).toBe(
    String.raw`t \_ &`,
  );
});

it("decodes unresolved reference labels and image alt text", async () => {
  const link = await show(String.raw`[x][missing\*&amp;]`);
  expect(link.textContent).toBe("[x][missing*&]");
  const image = await show(String.raw`![a \* &amp;][missing&amp;]`);
  expect(image.textContent).toBe("![a * &][missing&]");
});

it("round trips reference alt and title through a partial quote", async () => {
  const markdown = await show(
    String.raw`Before ![a \* \\_ &amp;amp;][pic] after.` +
      "\n\n" +
      String.raw`[pic]: https://example.org/photo.png "t \* \\_ &amp;amp;"`,
  );
  const paragraph = markdown.querySelector("p")!;
  const range = document.createRange();
  range.setStart(paragraph.firstChild!, 7);
  range.setEnd(paragraph.lastChild!, 1);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  const image = (await show(fragment.textContent)).querySelector("img");
  expect(image?.alt).toBe(String.raw`a * \_ &amp;`);
  expect(image?.title).toBe(String.raw`t * \_ &amp;`);
});

const punctuation = String.raw`Pattern \* [x] &amp;`;
const encodedPunctuation = String.raw`Pattern \\\* \[x\] &amp;amp;`;
const quoteTitle = `${punctuation} "double" 'single'`;
const encodedTitle =
  encodedPunctuation + " &quot;double&quot; &apos;single&apos;";

it.each([false, true])(
  "round trips image alt, link label, titles and prose in a quote (partial: %s)",
  async (partial) => {
    const source =
      `Before [${encodedPunctuation}](https://example.org/link "${encodedTitle}") and ` +
      `![${encodedPunctuation}](https://example.org/photo.png "${encodedTitle}") and ${encodedPunctuation} after.`;
    const markdown = await show(source);
    const paragraph = markdown.querySelector("p")!;
    const verify = (node: Element) => {
      expect(node.querySelector("a")?.textContent).toBe(punctuation);
      expect(node.querySelector("a")?.title).toBe(quoteTitle);
      expect(node.querySelector("img")?.alt).toBe(punctuation);
      expect(node.querySelector("img")?.title).toBe(quoteTitle);
      expect(node.textContent).toContain(` and ${punctuation}`);
    };
    verify(markdown);
    const range = document.createRange();
    if (partial) {
      range.setStart(paragraph.firstChild!, 7);
      const last = paragraph.lastChild as Text;
      range.setEnd(last, last.length - "after.".length);
    } else {
      range.selectNode(paragraph);
    }
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    verify(await show(fragment.textContent));
  },
);

it.each([false, true])(
  "round trips reference keys and definition titles in a quote (partial: %s)",
  async (partial) => {
    const key = String.raw`Key \* \[x\] &amp;`;
    const markdown = await show(
      `Before ![${encodedPunctuation}][${key}] after.\n\n[${key}]: https://example.org/photo.png "${encodedTitle}"`,
    );
    const paragraph = markdown.querySelector("p")!;
    const original = paragraph.querySelector("img");
    expect(original?.alt).toBe(punctuation);
    expect(original?.title).toContain('"double"');
    expect(original?.title).toContain("'single'");
    const range = document.createRange();
    if (partial) {
      range.setStart(paragraph.firstChild!, 7);
      range.setEnd(paragraph.lastChild!, 1);
    } else {
      range.selectNode(paragraph);
    }
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toContain(`][${key}]`);
    const replay = (await show(fragment.textContent)).querySelector("img");
    expect(replay?.alt).toBe(original?.alt);
    expect(replay?.title).toBe(original?.title);
    expect(replay?.getAttribute("src")).toBe(original?.getAttribute("src"));
  },
);

it("round trips a nonbreaking space in a partial prose quote", async () => {
  const markdown = await show("Before left&nbsp;right after.");
  const text = markdown.querySelector("p")!.firstChild as Text;
  const range = document.createRange();
  range.setStart(text, "Before ".length);
  range.setEnd(text, "Before left right".length);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toBe("left&nbsp;right");
  expect((await show(fragment.textContent)).textContent).toBe(
    "left\u00a0right",
  );
});

it("round trips a nonbreaking space in a reference annotation", async () => {
  const markdown = await show(
    'Before [left&nbsp;right][ref] after.\n\n[ref]: ./a&nbsp;b.md "left&nbsp;right"',
  );
  const paragraph = markdown.querySelector("p")!;
  const range = document.createRange();
  range.setStart(paragraph.firstChild!, 7);
  range.setEnd(paragraph.lastChild!, 1);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  expect(fragment.textContent).toContain("[left&nbsp;right][ref]");
  const link = (await show(fragment.textContent)).querySelector("a");
  expect(link?.textContent).toBe("left\u00a0right");
  expect(link?.title).toBe("left\u00a0right");
  expect(link?.getAttribute("href")).toBe(
    "/api/live-file?tid=7&path=%2Fworkspace%2Fa%C2%A0b.md",
  );
});
