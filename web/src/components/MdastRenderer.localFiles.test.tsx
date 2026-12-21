// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { DirectoryListing } from "../generated/protocol";
import { heldResponse } from "../test-support/heldResponse";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { joinSourceHighlight } from "../test-support/sourceHighlight";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";
import { FileContentPreview } from "./file-preview/FileContentPreview";

const roots = ownedRoots();
const context = {
  tid: 7,
  baseDir: "/w",
  ancestorPaths: [],
  openInFileViewer: vi.fn<(path: string) => void>(),
};
const fetchMock = vi.fn<typeof fetch>();

beforeEach(() => {
  context.openInFileViewer.mockClear();
  fetchMock.mockReset();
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

function markdown(text: string) {
  return (
    <LocalFileContext.Provider value={context}>
      <Markdown text={text} enableSourceToggle={false} />
    </LocalFileContext.Provider>
  );
}

async function mount(text: string) {
  const root = roots.create();
  await act(() => {
    roots.render(markdown(text), root);
  });
  return root;
}

function captions(root: ParentNode) {
  return Array.from(
    root.querySelectorAll(".local-file-expansion > figcaption"),
    (caption) => caption.textContent.trim(),
  );
}

function caption(panel: Element) {
  return panel.querySelector(":scope > figcaption")?.textContent.trim();
}

function controls(root: ParentNode) {
  return Array.from(
    root.querySelectorAll<HTMLButtonElement>("button[aria-expanded]"),
  );
}

function click(button: HTMLButtonElement) {
  return act(() => {
    button.click();
  });
}

it("resolves the encoded Claude plugin path to the original filename", async () => {
  const root = await mount(
    "- Path not found · [Path](<file:///tmp/a%26copy%3B%25%3C%3E%5C%23%3F%0A%20%20%20%20%20%20%20%20%5Bx%5D>)",
  );
  expect(
    root.querySelector("li a.local-file-link-label")?.getAttribute("title"),
  ).toBe("/tmp/a&copy;%<>\\#?\n        [x]");
});

describe("Markdown directory links", () => {
  const listing: DirectoryListing = {
    entries: [
      { name: "zebra", kind: "directory" },
      { name: "alias", kind: "directory", symlink_target: "zebra" },
      { name: ".hidden.txt", kind: "file" },
      { name: "broken", kind: "broken_symlink", symlink_target: "missing" },
      { name: "pipe", kind: "other" },
      { name: "lossy�.txt", kind: "file", name_lossy: true },
    ],
    total: 9,
  };

  function directoryResponse(body: DirectoryListing) {
    return new Response(JSON.stringify(body), {
      headers: { "Content-Type": "application/json" },
    });
  }

  function button(root: ParentNode, label: string) {
    return root.querySelector<HTMLButtonElement>(
      `button[aria-label="${label}"]`,
    );
  }

  async function expandDirectory() {
    fetchMock.mockResolvedValueOnce(directoryResponse(listing));
    const root = await mount("[d](/x/d/)");
    await click(controls(root)[0]!);
    await actPoll({
      description: "the directory listing",
      steps: 100,
      ready: () => root.querySelector(".directory-listing") !== null,
    });
    return { root, directory: root.querySelector(".directory-listing")! };
  }

  it("renders entries in server order with directory, symlink, hidden and truncation cues", async () => {
    const { directory } = await expandDirectory();
    expect(directory.textContent.replace(/\s+/g, " ")).toMatch(
      /zebra\/.*alias\/\s*→\s*zebra.*\.hidden\.txt.*broken\s*→\s*missing.*pipe.*lossy�\.txt.*… and 3 more/,
    );
    const hidden = directory.querySelectorAll(".directory-entry-hidden");
    expect(hidden).toHaveLength(1);
    expect(hidden[0]!.textContent).toContain(".hidden.txt");
  });

  it("normalizes the trailing slash and fetches only the directory while its rows are collapsed", async () => {
    const { directory } = await expandDirectory();
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fx%2Fd",
    ]);
    expect(
      controls(directory).map((toggle) => toggle.getAttribute("aria-expanded")),
    ).toEqual(["false", "false", "false"]);
  });

  it("places two levels of directory listings and a file preview beneath their owning rows", async () => {
    const { directory } = await expandDirectory();
    fetchMock
      .mockResolvedValueOnce(
        directoryResponse({
          entries: [{ name: "inner", kind: "directory" }],
          total: 1,
        }),
      )
      .mockResolvedValueOnce(
        directoryResponse({
          entries: [{ name: "nested.txt", kind: "file" }],
          total: 1,
        }),
      )
      .mockResolvedValueOnce(
        new Response("Contents of the nested file", {
          headers: { "Content-Type": "text/plain" },
        }),
      );

    async function expandRow(listing: Element, path: string) {
      const toggle = button(listing, `Expand ${path}`)!;
      const header = toggle.closest(".expandable-card-header")!;
      expect(header.parentElement?.parentElement).toBe(listing);
      await click(toggle);
      const panel = header.nextElementSibling;
      expect(panel, `expansion beneath the row for ${path}`).not.toBeNull();
      return panel!;
    }

    const zebraPanel = await expandRow(directory, "/x/d/zebra");
    await actPoll({
      description: "the zebra directory listing beneath its row",
      steps: 100,
      ready: () => zebraPanel.querySelector(".directory-listing") !== null,
    });
    const zebraListing = zebraPanel.querySelector(".directory-listing")!;

    const innerPanel = await expandRow(zebraListing, "/x/d/zebra/inner");
    await actPoll({
      description: "the inner directory listing beneath its row",
      steps: 100,
      ready: () => innerPanel.querySelector(".directory-listing") !== null,
    });
    const innerListing = innerPanel.querySelector(".directory-listing")!;

    const filePanel = await expandRow(
      innerListing,
      "/x/d/zebra/inner/nested.txt",
    );
    await actPoll({
      description: "the nested file preview beneath its row",
      steps: 100,
      ready: () =>
        filePanel.textContent.includes("Contents of the nested file"),
    });
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fx%2Fd",
      "/_/api/live-file?tid=7&path=%2Fx%2Fd%2Fzebra",
      "/_/api/live-file?tid=7&path=%2Fx%2Fd%2Fzebra%2Finner",
      "/_/api/live-file?tid=7&path=%2Fx%2Fd%2Fzebra%2Finner%2Fnested.txt",
    ]);
  });

  it("fetches and renders a file preview beneath its filename on expansion", async () => {
    const { directory } = await expandDirectory();
    fetchMock.mockResolvedValueOnce(
      new Response("Contents of the hidden file", {
        headers: { "Content-Type": "text/plain" },
      }),
    );

    await click(button(directory, "Expand /x/d/.hidden.txt")!);
    await actPoll({
      description: "the nested file preview",
      steps: 100,
      ready: () =>
        directory.textContent.includes("Contents of the hidden file"),
    });
    const preview = directory.querySelector(".expandable-card-body");
    expect(preview?.previousElementSibling?.matches("figcaption")).toBe(true);
    expect(
      preview?.previousElementSibling?.querySelector(
        ".expandable-card-label > a + .btn-copy",
      ),
    ).not.toBeNull();
    const annotatedRows = Array.from(
      directory.querySelectorAll(
        ".expandable-card-label > .directory-entry-target",
      ),
      (target) => {
        const copy = target.previousElementSibling!;
        expect(copy.matches(".btn-copy")).toBe(true);
        return [copy.previousElementSibling?.textContent, target.textContent];
      },
    );
    expect(annotatedRows).toEqual([
      ["alias/", " → zebra"],
      ["broken", " → missing"],
    ]);
    expect(preview?.textContent).toContain("Contents of the hidden file");
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fx%2Fd",
      "/_/api/live-file?tid=7&path=%2Fx%2Fd%2F.hidden.txt",
    ]);
  });

  it("offers actions for expandable entries and opens a file row in the viewer", async () => {
    const { root, directory } = await expandDirectory();
    const fileViewerLabel = "Open /x/d/.hidden.txt in the file viewer";
    expect(
      Array.from(directory.querySelectorAll("button[aria-label]"), (control) =>
        control.getAttribute("aria-label"),
      ).sort(),
    ).toEqual([
      "Expand /x/d/.hidden.txt",
      "Expand /x/d/alias",
      "Expand /x/d/zebra",
      fileViewerLabel,
    ]);
    expect(button(root, "Open /x/d in the file viewer")).not.toBeNull();
    await click(button(directory, fileViewerLabel)!);
    expect(context.openInFileViewer.mock.calls).toEqual([["/x/d/.hidden.txt"]]);
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });
});

describe("Markdown local file layout", () => {
  beforeEach(() => {
    fetchMock.mockImplementation(() => new Promise(() => {}));
  });

  it("renders a Markdown file link as a chip with the toggle after the viewer action", async () => {
    const root = await mount("See [notes](notes.md).");
    const chip = root.querySelector(".file-reference-chip")!;
    expect(
      chip.querySelector(":scope > a.local-file-link-label")?.textContent,
    ).toBe("notes");
    const actions = chip.lastElementChild!;
    const [viewer, toggle] = actions.children;
    expect(viewer?.getAttribute("aria-label")).toBe(
      "Open /w/notes.md in the file viewer",
    );
    expect(toggle?.getAttribute("aria-label")).toBe("Expand /w/notes.md");
    expect(toggle?.classList.contains("msg-action-btn")).toBe(true);
    expect(actions.lastElementChild).toBe(toggle);
  });

  it("renders code spans in an embed's alt text as code", async () => {
    const root = await mount("![the `plot.png` chart](/w/plot.png)");
    const label = root.querySelector("a.local-file-link-label")!;
    expect(label.textContent).toBe("the plot.png chart");
    expect(label.querySelector("code")?.textContent).toBe("plot.png");
  });

  it("places local embed controls after an enclosing web link", async () => {
    const root = await mount(
      "[**![shot](/w/shot.png)**](https://example.org/).",
    );
    const paragraph = root.querySelector("p")!;
    const anchor = paragraph.querySelector("a")!;
    const buttons = anchor.nextElementSibling!;
    expect(anchor.href).toBe("https://example.org/");
    expect(anchor.textContent).toBe("shot");
    expect(paragraph.querySelector("a button")).toBeNull();
    expect(buttons.classList.contains("local-file-link-controls")).toBe(true);
    expect(
      buttons.querySelector(
        'button[aria-label="Open /w/shot.png in the file viewer"]',
      ),
    ).not.toBeNull();
    const [toggle] = controls(buttons);
    expect(toggle?.getAttribute("aria-expanded")).toBe("true");
    expect(caption(paragraph.nextElementSibling!)).toBe("/w/shot.png");

    await click(toggle!);
    expect(paragraph.nextElementSibling).toBeNull();
  });

  it("expands embeds and places manually opened links in document order after the paragraph", async () => {
    const root = await mount(
      "See [PNG link](/x/link.png) and ![Text embed](/x/embed.txt).",
    );
    const paragraph = root.querySelector("p")!;
    const buttons = controls(paragraph);
    expect(buttons).toHaveLength(2);
    const link = buttons[0]!;
    const embed = buttons[1]!;

    expect(paragraph.querySelector("figure")).toBeNull();
    expect(link.getAttribute("aria-expanded")).toBe("false");
    expect(embed.getAttribute("aria-expanded")).toBe("true");
    expect(caption(paragraph.nextElementSibling!)).toBe("/x/embed.txt");
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fx%2Fembed.txt",
    ]);

    await click(link);
    expect(link.getAttribute("aria-expanded")).toBe("true");
    expect(captions(root)).toEqual(["/x/link.png", "/x/embed.txt"]);

    await click(embed);
    expect(embed.getAttribute("aria-expanded")).toBe("false");
    expect(caption(paragraph.nextElementSibling!)).toBe("/x/link.png");
  });

  it("gives a local file label a new-tab destination", async () => {
    const root = await mount("[Report](<docs/my report.txt>)");
    const label = root.querySelector<HTMLAnchorElement>("p a");

    expect(label?.textContent).toBe("Report");
    expect(label?.getAttribute("href")).toBe(
      "/_/api/live-file?tid=7&path=%2Fw%2Fdocs%2Fmy%20report.txt",
    );
    expect(label?.target).toBe("_blank");
    expect(label?.relList.contains("noopener")).toBe(true);
    expect(label?.relList.contains("noreferrer")).toBe(true);
  });

  it.each([
    ["[r](docs/r.html)", "/_/preview?tid=7&path=%2Fw%2Fdocs%2Fr.html"],
    ["[d](d.svg)", "/_/preview?tid=7&path=%2Fw%2Fd.svg"],
    ["[p](p.png)", "/_/api/live-file?tid=7&path=%2Fw%2Fp.png"],
  ])("gives %s the expected new-tab destination", async (text, href) => {
    const root = await mount(text);
    const label = root.querySelector<HTMLAnchorElement>("p a");
    expect(label?.getAttribute("href")).toBe(href);
    expect(label?.target).toBe("_blank");
  });

  it.each(["/w/report.txt", "/w/report.html"])(
    "prevents navigation and toggles the preview on a plain label click for %s",
    async (path) => {
      const root = await mount("[Report](" + path + ")");
      const label = root.querySelector("p a")!;
      expect(captions(root)).toEqual([]);

      for (const expected of [[path], []]) {
        const event = new MouseEvent("click", {
          bubbles: true,
          cancelable: true,
        });
        await act(() => {
          label.dispatchEvent(event);
        });

        expect(event.defaultPrevented).toBe(true);
        expect(captions(root)).toEqual(expected);
      }
    },
  );

  it.each([
    ["Ctrl-click", "/w/report.txt", "click", { ctrlKey: true }],
    ["middle click", "/w/report.txt", "auxclick", { button: 1 }],
    ["Ctrl-click", "/w/report.html", "click", { ctrlKey: true }],
    ["middle click", "/w/report.html", "auxclick", { button: 1 }],
  ] as const)(
    "leaves %s on the label for %s to the browser",
    async (_name, path, type, init) => {
      const root = await mount("[Report](" + path + ")");
      const label = root.querySelector("p a")!;
      const event = new MouseEvent(type, {
        ...init,
        bubbles: true,
        cancelable: true,
      });
      await act(() => {
        label.dispatchEvent(event);
      });

      expect(event.defaultPrevented).toBe(false);
      expect(captions(root)).toEqual([]);
      expect(fetchMock).not.toHaveBeenCalled();
    },
  );

  it("wraps the preview image in a new-tab link to the file", async () => {
    const response = new Response(null, {
      headers: { "Content-Type": "image/png" },
    });
    vi.spyOn(response, "blob").mockResolvedValue(
      new Blob([new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10])], {
        type: "image/png",
      }),
    );
    fetchMock.mockResolvedValue(response);
    const root = await mount("![Screenshot](/w/shot.png)");
    await actPoll({
      description: "the preview image",
      ready: () => root.querySelector("figure img") !== null,
    });

    const link = root.querySelector("figure img")!.closest("a");
    expect(link?.getAttribute("href")).toBe(
      "/_/api/live-file?tid=7&path=%2Fw%2Fshot.png",
    );
    expect(link?.target).toBe("_blank");
    expect(link?.relList.contains("noopener")).toBe(true);
    expect(link?.relList.contains("noreferrer")).toBe(true);
  });

  it("places each consecutive embed panel immediately after its source line", async () => {
    const root = await mount(
      "First ![one](/x/one.txt)\nSecond ![two](/x/two.txt)",
    );
    const [first, second] = controls(root);
    const firstLine = first!.closest("p")!;
    const secondLine = second!.closest("p")!;
    const firstPanels = firstLine.nextElementSibling!;

    expect(caption(firstPanels)).toBe("/x/one.txt");
    expect(firstPanels.nextElementSibling).toBe(secondLine);
    expect(caption(secondLine.nextElementSibling!)).toBe("/x/two.txt");
  });

  it("orders two opened previews by their links on the same line", async () => {
    const root = await mount(
      "[one](/x/one.txt) and [two](/x/two.txt)\nFollowing line.",
    );
    await click(controls(root)[1]!);
    await click(controls(root)[0]!);

    const [first, second] = controls(root);
    const line = first!.closest("p")!;
    const firstPanel = line.nextElementSibling!;
    const secondPanel = firstPanel.nextElementSibling!;
    expect(second!.closest("p")).toBe(line);
    expect(caption(firstPanel)).toBe("/x/one.txt");
    expect(caption(secondPanel)).toBe("/x/two.txt");
    expect(secondPanel.nextElementSibling?.textContent).toBe("Following line.");
  });

  it("keeps an open preview specific to its original link when a line streams in", async () => {
    const firstLine = "[original](/w/same.md)";
    const root = await mount(firstLine);
    await click(controls(root)[0]!);

    await act(() => {
      roots.render(markdown(firstLine + "\n[repeated](/w/same.md)"), root);
    });

    const [original, repeated] = controls(root);
    expect(original?.getAttribute("aria-expanded")).toBe("true");
    expect(repeated?.getAttribute("aria-expanded")).toBe("false");
    const panels = original!.closest("p")!.nextElementSibling!;
    expect(caption(panels)).toBe("/w/same.md");
    expect(panels.nextElementSibling).toBe(repeated!.closest("p"));
    expect(panels.nextElementSibling?.nextElementSibling).toBeNull();
  });

  it.each([
    "opening an earlier preview",
    "appending a line",
    "closing streamed emphasis",
  ] as const)("keeps an open nested preview when %s", async (change) => {
    const response = heldResponse(new Response("[nested](/w/nested.txt)"));
    fetchMock
      .mockReturnValueOnce(response.pending)
      .mockImplementation(() => new Promise(() => {}));
    const text =
      change === "closing streamed emphasis"
        ? "*First\nSecond ![outer](/w/outer.md)"
        : "[earlier](/w/earlier.txt)\n![outer](/w/outer.md)";
    const root = await mount(text);
    await response.deliver();
    const nestedControl = () =>
      root.querySelector<HTMLButtonElement>(
        '.local-file-expansion button[aria-label$=" /w/nested.txt"]',
      );
    await actPoll({
      description: "the nested Markdown preview's expansion control",
      ready: () => nestedControl() !== null,
    });
    const nested = nestedControl()!;
    await click(nested);
    expect(nested.getAttribute("aria-expanded")).toBe("true");

    if (change === "opening an earlier preview") {
      await click(controls(root)[0]!);
      expect(captions(root)).toContain("/w/earlier.txt");
    } else if (change === "appending a line") {
      await act(() => {
        roots.render(markdown(text + "\nAppended line."), root);
      });
      expect(root.textContent).toContain("Appended line.");
    } else {
      await act(() => {
        roots.render(markdown(text + "*"), root);
      });
      expect(root.querySelector("p > em > br")).not.toBeNull();
    }

    expect(nestedControl()).toBe(nested);
    expect(nestedControl()?.getAttribute("aria-expanded")).toBe("true");
    expect(captions(root)).toContain("/w/nested.txt");
    expect(
      fetchMock.mock.calls.filter(
        ([url]) => url === "/_/api/live-file?tid=7&path=%2Fw%2Fouter.md",
      ),
    ).toHaveLength(1);
    await joinSourceHighlight(root);
  });

  it("keeps all single-line text together before its preview", async () => {
    const root = await mount("Before ![file](/x/a.txt) after.");
    const paragraph = root.querySelector("p")!;

    expect(paragraph.textContent.replace(/\s+/g, " ")).toBe(
      "Before file after.",
    );
    expect(paragraph.getAttribute("data-markdown")).toBe(
      "Before ![file](/x/a.txt) after.",
    );
    expect(caption(paragraph.nextElementSibling!)).toBe("/x/a.txt");
    expect(paragraph.nextElementSibling?.nextElementSibling).toBeNull();
  });

  it.each([
    ["heading", "## ![file](/x/a.txt)", "h2"],
    ["table", "| File |\n| --- |\n| ![file](/x/a.txt) |\n", "table"],
    ["loose task item", "- [ ] ![file](/x/a.txt)\n\n- [ ] More", "li > p"],
  ])("places a preview after its %s host", async (_name, text, selector) => {
    const root = await mount(text);
    const host = root.querySelector(selector)!;
    expect(host.querySelector("figure")).toBeNull();
    expect(captions(host.nextElementSibling!)).toEqual(["/x/a.txt"]);
  });

  it("expands a task item link without changing its disabled checkbox", async () => {
    const root = await mount("- [ ] [file](/x/a.txt)");
    const item = root.querySelector("li")!;
    const checkbox = item.querySelector("input")!;
    expect(checkbox.disabled).toBe(true);
    expect(checkbox.checked).toBe(false);
    expect(item.querySelector("figure")).toBeNull();

    await click(controls(item)[0]!);

    expect(captions(item)).toEqual(["/x/a.txt"]);
    expect(checkbox.checked).toBe(false);
  });

  it("keeps each list preview in its own item and before its nested list", async () => {
    const root = await mount(
      "- outer ![first](/x/first.txt)\n  - nested ![second](/x/second.txt)",
    );
    const outer = root.querySelector(".markdown > ul > li")!;
    const outerPanels = outer.querySelector(":scope > figure")!;
    const nestedList = outerPanels.nextElementSibling!;

    expect(caption(outerPanels)).toBe("/x/first.txt");
    expect(nestedList.tagName).toBe("UL");
    expect(caption(nestedList.querySelector("li > figure")!)).toBe(
      "/x/second.txt",
    );
  });

  it("places both multiline item previews before the nested list", async () => {
    const root = await mount(
      "- First ![one](/x/one.txt)\n  Second ![two](/x/two.txt)\n  - Nested item",
    );
    const outer = root.querySelector(".markdown > ul > li")!;
    const [first, second] = controls(outer);
    const figures = [...outer.querySelectorAll(":scope > figure")];
    const [firstPanels, secondPanels] = figures;
    expect(firstPanels!.previousElementSibling?.contains(first!)).toBe(true);
    expect(secondPanels!.previousElementSibling?.contains(second!)).toBe(true);
    expect(caption(firstPanels!)).toBe("/x/one.txt");
    expect(caption(secondPanels!)).toBe("/x/two.txt");
    expect(secondPanels!.nextElementSibling).toBe(
      outer.querySelector(":scope > ul"),
    );
  });

  it("discards overrides when Markdown replaces existing text", async () => {
    const root = await mount("[first](/w/first.md)");
    await click(controls(root)[0]!);
    expect(captions(root)).toEqual(["/w/first.md"]);

    await act(() => {
      roots.render(markdown("[second](/w/second.md)"), root);
    });

    expect(controls(root)[0]?.getAttribute("aria-expanded")).toBe("false");
    expect(captions(root)).toEqual([]);
  });

  it("preserves a preview opened before more Markdown streams in", async () => {
    const first = "[file](rel.png)\n\n";
    const root = await mount(first);
    await click(controls(root)[0]!);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fw%2Frel.png",
    ]);

    await act(() => {
      roots.render(markdown(first + "Next paragraph."), root);
    });
    expect(root.textContent).toContain("Next paragraph.");
    expect(controls(root)[0]!.getAttribute("aria-expanded")).toBe("true");
    expect(captions(root)).toEqual(["/w/rel.png"]);
  });

  it("keeps a streamed embed collapsed when an enclosing link is completed", async () => {
    const first = "[![shot](/w/shot.png)]";
    const root = await mount(first);
    expect(captions(root)).toEqual(["/w/shot.png"]);
    await click(controls(root)[0]!);
    expect(captions(root)).toEqual([]);

    await act(() => {
      roots.render(markdown(first + "(/w/report.md)"), root);
    });

    expect(
      controls(root).map((button) => button.getAttribute("aria-label")),
    ).toEqual(["Expand /w/shot.png", "Expand /w/report.md"]);
    expect(root.querySelector("a button")).toBeNull();
    expect(captions(root)).toEqual([]);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fw%2Fshot.png",
    ]);
  });

  it("does not transfer expansion when an append turns the earlier link into code", async () => {
    const first = "Example: `[a](/work/a)";
    const root = await mount(first);
    await click(controls(root)[0]!);
    expect(captions(root)).toEqual(["/work/a"]);

    await act(() => {
      roots.render(markdown(first + "` then [b](/work/b)"), root);
    });

    expect(root.querySelector("code")?.textContent).toBe("[a](/work/a)");
    expect(
      controls(root).map((button) => button.getAttribute("aria-label")),
    ).toEqual(["Expand /work/b"]);
    expect(captions(root)).toEqual([]);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fwork%2Fa",
    ]);
  });

  it("keeps separate overrides for repeated links and embeds to the same path", async () => {
    const first = "[one](/w/same.md) [two](/w/same.md) ![embed](/w/same.md)";
    const root = await mount(first);
    await click(controls(root)[1]!);
    await click(controls(root)[2]!);

    await act(() => {
      roots.render(markdown(first + " [three](/w/same.md)"), root);
    });

    expect(
      controls(root).map((button) => button.getAttribute("aria-expanded")),
    ).toEqual(["false", "true", "false", "false"]);
    expect(captions(root)).toEqual(["/w/same.md"]);
  });

  it("renders local destinations inert without a provider and preserves web links", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        <Markdown
          text="[Local link](/x/local.png) ![Local embed](/x/embed.png) [Web](https://example.org)"
          enableSourceToggle={false}
        />,
        root,
      );
    });

    expect(
      Array.from(
        root.querySelectorAll("span.local-file-link-inert"),
        (span) => span.textContent,
      ),
    ).toEqual(["Local link", "Local embed"]);
    const anchors = root.querySelectorAll("a");
    expect(anchors).toHaveLength(1);
    expect(anchors[0]!.getAttribute("href")).toBe("https://example.org/");
    expect(anchors[0]!.target).toBe("_blank");
    expect(controls(root)).toHaveLength(0);
    expect(captions(root)).toEqual([]);
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("leaves a relative embed inert when the session directory is unknown", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        <LocalFileContext.Provider value={{ ...context, baseDir: null }}>
          <Markdown
            text="![Local embed](relative.md)"
            enableSourceToggle={false}
          />
        </LocalFileContext.Provider>,
        root,
      );
    });

    expect(root.querySelector("span.local-file-link-inert")?.textContent).toBe(
      "Local embed",
    );
    expect(root.querySelector("a, img, button, figure")).toBeNull();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("copies the full file path from the preview caption", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    const root = await mount("![Report](<docs/my report.txt>)");
    const copy = root.querySelector<HTMLButtonElement>(
      'figcaption button[title="Copy to clipboard"]',
    )!;

    await click(copy);

    expect(writeText).toHaveBeenCalledExactlyOnceWith("/w/docs/my report.txt");
  });
});

describe("Markdown file previews", () => {
  it("renders a file expando's soft wrap without a line break", async () => {
    const text = "Wrapped prose\ncontinues here.";
    const response = heldResponse(new Response(text));
    fetchMock.mockReturnValue(response.pending);
    const root = await mount("![notes](./notes.md)");
    await response.deliver();
    const selector = ".local-file-expansion .markdown p";
    await actPoll({
      description: "Markdown file expando paragraph",
      ready: () => root.querySelector(selector) !== null,
    });
    expect(root.querySelector(selector)?.textContent).toBe(text);
    expect(root.querySelector(`${selector} br`)).toBeNull();
    await joinSourceHighlight(root);
  });

  it("leaves relative embeds inert in a relative document with no base", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        <LocalFileContext.Provider value={{ ...context, baseDir: null }}>
          <FileContentPreview
            filePath="docs/a.md"
            content="![notes](notes.md)"
          />
        </LocalFileContext.Provider>,
        root,
      );
    });

    expect(root.querySelector(".local-file-link-inert")?.textContent).toBe(
      "notes",
    );
    expect(root.querySelector("a")).toBeNull();
    expect(controls(root)).toHaveLength(0);
    expect(captions(root)).toEqual([]);
    expect(fetchMock).not.toHaveBeenCalled();
    await joinSourceHighlight(root);
  });

  it("resets a preview's Markdown link expansion when its document changes", async () => {
    fetchMock.mockImplementation(() => new Promise(() => {}));
    const root = roots.create();
    async function show(filePath: string, content: string) {
      await act(() => {
        roots.render(
          <LocalFileContext.Provider value={context}>
            <FileContentPreview filePath={filePath} content={content} />
          </LocalFileContext.Provider>,
          root,
        );
      });
    }
    await show("/w/a.md", "[open](other.md)");
    await joinSourceHighlight(root);
    await click(
      root.querySelector<HTMLButtonElement>('button[title="Show rendered"]')!,
    );
    await click(controls(root)[0]!);
    expect(captions(root)).toEqual(["/w/other.md"]);

    await show("/w/b.md", "![self](b.md)");
    expect(controls(root)[0]?.getAttribute("aria-expanded")).toBe("false");
    expect(captions(root)).toEqual([]);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fw%2Fother.md",
    ]);
    await joinSourceHighlight(root);
  });

  it("resolves links against the previewed file's directory", async () => {
    fetchMock.mockImplementation(() => new Promise(() => {}));
    const root = roots.create();
    await act(() => {
      roots.render(
        <LocalFileContext.Provider value={context}>
          <FileContentPreview
            filePath="/w/docs/a.md"
            content="[image](img/p.png)"
          />
        </LocalFileContext.Provider>,
        root,
      );
    });

    expect(fetchMock).not.toHaveBeenCalled();
    await click(controls(root)[0]!);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      "/_/api/live-file?tid=7&path=%2Fw%2Fdocs%2Fimg%2Fp.png",
    ]);
    await joinSourceHighlight(root);
  });

  it("expands a self-embedded Markdown file one level and lets users open it again", async () => {
    const first = heldResponse(new Response("![again](./a.md)"));
    const second = heldResponse(new Response("![again](./a.md)"));
    fetchMock
      .mockReturnValueOnce(first.pending)
      .mockReturnValueOnce(second.pending);
    const root = await mount("![first](/w/docs/a.md)");
    await first.deliver();
    const request = "/_/api/live-file?tid=7&path=%2Fw%2Fdocs%2Fa.md";
    await actPoll({
      description: "the self-embedded file's expansion control",
      ready: () => controls(root).length >= 2,
    });

    expect(captions(root)).toEqual(["/w/docs/a.md"]);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([request]);
    const repeated = controls(root)[1]!;
    expect(repeated.getAttribute("aria-expanded")).toBe("false");

    await click(repeated);
    await second.deliver();
    await actPoll({
      description: "the manually opened file's expansion control",
      ready: () => controls(root).length >= 3,
    });
    expect(captions(root)).toEqual(["/w/docs/a.md", "/w/docs/a.md"]);
    expect(fetchMock.mock.calls.map(([url]) => url)).toEqual([
      request,
      request,
    ]);
    expect(controls(root)[2]!.getAttribute("aria-expanded")).toBe("false");
    const panels = root.querySelectorAll("figure.local-file-expansion");
    await joinSourceHighlight(panels[1]!);
    await joinSourceHighlight(panels[0]!);
  });
});

describe("Markdown local file quote source", () => {
  const link = '[log.txt](./log.txt "Run output")';
  const image = '![plot](./plot.png "Chart")';
  const splitSource = `Start *here* ${image}\nFinish  __now__ with ![other](./other.png).`;

  beforeEach(() => {
    fetchMock.mockImplementation(() => new Promise(() => {}));
  });

  it.each([true, false])(
    "preserves file link and image Markdown with local access set to %s",
    async (hasAccess) => {
      const root = roots.create();
      const text = `See ${link} and ${image}.`;
      await act(() => {
        roots.render(
          hasAccess ? (
            markdown(text)
          ) : (
            <Markdown text={text} enableSourceToggle={false} />
          ),
          root,
        );
      });
      expect(
        Array.from(root.querySelectorAll("span.local-file-link"), (span) =>
          span.getAttribute("data-markdown"),
        ),
      ).toEqual([link, image]);
    },
  );

  it("preserves a literal reference in a quoted local link label", async () => {
    const root = await mount("[a [b]](./file.txt)");
    const link = root.querySelector(".local-file-link")!;
    expect(link.querySelector(".local-file-link-label")!.textContent).toBe(
      "a [b]",
    );
    const source = link.getAttribute("data-markdown")!;
    expect(source).toBe("[a &#91;b&#93;](./file.txt)");

    const reparsed = await mount(`${source}\n\n[b]: x`);
    const labels = reparsed.querySelectorAll(".local-file-link-label");
    expect(Array.from(labels, (label) => label.textContent)).toEqual(["a [b]"]);
  });

  it("keeps an all-space inline code label the same length after reparsing", async () => {
    const root = await mount("[a `  ` b](./file.txt)");
    const link = root.querySelector(".local-file-link")!;
    const source = link.getAttribute("data-markdown")!;
    expect(source).toBe("[a `  ` b](./file.txt)");
    const reparsed = await mount(source);
    expect(reparsed.querySelector(".local-file-link code")!.textContent).toBe(
      "  ",
    );
  });

  it("marks both a group of previews and its figures for removal from quotes", async () => {
    const root = await mount(`## ${image} and ![other](./other.png)`);
    const group = root.querySelector(".local-file-expansions")!;
    expect(group.getAttribute("data-markdown")).toBe("");
    expect(
      Array.from(
        group.querySelectorAll("figure.local-file-expansion"),
        (figure) => figure.getAttribute("data-markdown"),
      ),
    ).toEqual(["", ""]);
  });

  it.each([false, true])(
    "quotes a whole paragraph split by an expanded image as one source block (reverse: %s)",
    async (reverse) => {
      const root = await mount(splitSource);
      const [first, continuation] = root.querySelectorAll(".markdown > p");
      expect(
        first!.nextElementSibling?.matches("figure.local-file-expansion"),
      ).toBe(true);
      expect(
        continuation!.nextElementSibling?.matches(
          "figure.local-file-expansion",
        ),
      ).toBe(true);
      expect(continuation!.hasAttribute("data-markdown-part")).toBe(true);
      const start = first!.firstChild as Text;
      const end = continuation!.lastChild as Text;
      const selection = window.getSelection()!;
      if (reverse) selection.setBaseAndExtent(end, end.length, start, 0);
      else selection.setBaseAndExtent(start, 0, end, end.length);

      const fragment = extractFragment(selection.getRangeAt(0), "");
      selection.removeAllRanges();
      insertMarkdownSyntax(fragment);

      expect(fragment.children).toHaveLength(1);
      const replacement = fragment.querySelector<HTMLElement>("p > span")!;
      expect(replacement.style.whiteSpace).toBe("pre-wrap");
      expect(replacement.textContent).toBe(splitSource);
    },
  );

  it.each([false, true])(
    "quotes a whole blockquote before its expanded preview (reverse: %s)",
    async (reverse) => {
      const source = `> See ${image} and finish.`;
      const root = await mount(source);
      const paragraph = root.querySelector("blockquote p")!;
      expect(paragraph.nextElementSibling?.getAttribute("data-markdown")).toBe(
        "",
      );
      const start = paragraph.firstChild as Text;
      const end = paragraph.lastChild as Text;
      const selection = window.getSelection()!;
      if (reverse) selection.setBaseAndExtent(end, end.length, start, 0);
      else selection.setBaseAndExtent(start, 0, end, end.length);

      const fragment = extractFragment(selection.getRangeAt(0), "");
      selection.removeAllRanges();
      insertMarkdownSyntax(fragment);
      expect(fragment.textContent).toBe(source);
    },
  );

  it.each([
    "__Before__ [log output](<./a  b.txt> 'Run output')",
    "*Read* [guide](./guide.md)",
    "## *Read* [guide](./guide.md)",
  ])("quotes %s through text endpoints in either direction", async (source) => {
    const root = await mount(source);
    const start = root.querySelector("strong, em")!.firstChild as Text;
    const label = root.querySelector(".local-file-link-label")!;
    expect(label.nextElementSibling?.matches(".local-file-link-controls")).toBe(
      true,
    );
    const end = label.lastChild as Text;
    const selection = window.getSelection()!;
    for (const reverse of [false, true]) {
      if (reverse) selection.setBaseAndExtent(end, end.length, start, 0);
      else selection.setBaseAndExtent(start, 0, end, end.length);

      const fragment = extractFragment(selection.getRangeAt(0), "");
      selection.removeAllRanges();
      insertMarkdownSyntax(fragment);
      expect(fragment.textContent).toBe(source);
    }
  });

  it("keeps legacy conversion when a selection ends inside a local link label", async () => {
    const root = await mount("Before [log output](./log.txt) after.");
    const paragraph = root.querySelector(".markdown p")!;
    const label = paragraph.querySelector("a.local-file-link-label")!;
    const range = document.createRange();
    range.setStart(paragraph.firstChild!, 2);
    range.setEnd(label.firstChild!, 3);

    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);
    expect(fragment.textContent).toBe('fore [log](./log.txt "/w/log.txt")');
  });

  it("falls back when a selection ends partway through a split paragraph", async () => {
    const root = await mount(splitSource);
    const [first, continuation] = root.querySelectorAll(".markdown > p");
    const range = document.createRange();
    range.setStart(first!.firstChild!, 0);
    range.setEnd(continuation!.firstChild!, "Finish".length);
    const fragment = extractFragment(range, "");
    insertMarkdownSyntax(fragment);

    expect(Array.from(fragment.childNodes, (node) => node.textContent)).toEqual(
      [`Start _here_ ${image}`, "Finish"],
    );
  });
});
