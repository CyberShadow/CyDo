// @vitest-environment jsdom
import type { ComponentChild } from "preact";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type {
  GitChangedFile,
  GitCommitView,
  GitFileDiff,
} from "../generated/protocol";
import { heldResponse } from "../test-support/heldResponse";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { LocalFileContext } from "./LocalFileContext";
import { GitCommitChip } from "./git/GitCommitChip";
import { GitSubjectBatchProvider } from "./git/GitSubjectBatch";
import { Markdown } from "./Markdown";

const roots = ownedRoots();
const context = {
  tid: 7,
  baseDir: "/w",
  ancestorPaths: [],
  openInFileViewer: vi.fn<(path: string) => void>(),
};
const fetchMock = vi.fn<typeof fetch>();
const observers = new Map<Element, () => void>();

beforeEach(() => {
  fetchMock.mockReset();
  vi.stubGlobal("fetch", fetchMock);
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      private target!: Element;

      constructor(
        private readonly callback: (
          entries: { isIntersecting: boolean }[],
        ) => void,
      ) {}

      observe(target: Element) {
        this.target = target;
        observers.set(target, () => {
          this.callback([{ isIntersecting: true }]);
        });
      }

      unobserve(target: Element) {
        observers.delete(target);
      }

      disconnect() {
        observers.delete(this.target);
      }
    },
  );
});

afterEach(() => {
  observers.clear();
  vi.unstubAllGlobals();
});

const hash = "9c1cb40d" + "a".repeat(32);
const parent = "defaced" + "b".repeat(33);
const referencedHash = "abc1234" + "c".repeat(33);
const author = {
  name: "Ada",
  email: "ada@example.org",
  date: "2026-06-01T12:00:00+00:00",
};
const commit: GitCommitView = {
  repository: "/r",
  hash,
  author,
  committer: author,
  parents: [],
  subject: "Fix it",
  body: "Reverts abc1234 and deadbee.",
  message_references: [{ text: "abc1234", hash: referencedHash }],
  files: [],
  total_files: 0,
  total_added: 0,
  total_deleted: 0,
};

const modified: GitChangedFile = {
  status: "modified",
  path: "src/a b.ts",
  old_mode: "100644",
  new_mode: "100644",
  old_oid: "1".repeat(40),
  new_oid: "2".repeat(40),
  binary: false,
  added: 3,
  deleted: 1,
};
const renamed: GitChangedFile = {
  ...modified,
  status: "renamed",
  old_path: "old name.ts",
};
const textDiff: GitFileDiff = {
  kind: "text",
  hunks: [
    {
      old_start: 7,
      old_lines: 1,
      new_start: 9,
      new_lines: 1,
      lines: ["-before", "+after"],
    },
  ],
};

function mount(
  text: string,
  base: typeof context | { webUrl: URL } | null = context,
) {
  return mountRenderer(
    <Markdown text={text} enableSourceToggle={false} />,
    base,
  );
}

async function mountRenderer(
  renderer: ComponentChild,
  base: typeof context | { webUrl: URL } | null = context,
) {
  const root = roots.create();
  await act(() => {
    roots.render(
      <LocalFileContext.Provider value={base}>
        {renderer}
      </LocalFileContext.Provider>,
      root,
    );
  });
  return root;
}

function click(element: HTMLElement) {
  return act(() => {
    element.click();
  });
}

function intersect() {
  return act(() => {
    for (const [element, notify] of [...observers]) {
      if (!element.classList.contains("git-commit-chip")) notify();
    }
  });
}

function requests() {
  return fetchMock.mock.calls.map(([url]) => url);
}

function figure(root: ParentNode) {
  return root.querySelector("figure.local-file-expansion");
}

function captionHash(card: ParentNode) {
  return card.querySelector(
    ":scope > figcaption.local-file-expansion-caption > .tool-path-wrap > code.git-commit-hash",
  );
}

function toggle(root: ParentNode) {
  return root.querySelector<HTMLButtonElement>("button[aria-expanded]")!;
}

function waitForText(root: Node, text: string) {
  return actPoll({
    description: JSON.stringify(text),
    steps: 100,
    ready: () => root.textContent?.includes(text) === true,
  });
}

async function loadCommit(view: GitCommitView = commit) {
  fetchMock.mockResolvedValueOnce(Response.json(view));
  const root = await mount("![commit](x-git-object:9c1cb40d)");
  await intersect();
  await waitForText(root, view.subject);
  return root;
}

it("renders a collapsed commit chip with only an expansion button", async () => {
  const root = await mount("[9c1cb40d](x-git-object:9c1cb40d)");
  const chip = root.querySelector(
    ".git-commit-reference .task-link.task-link-chip",
  )!;
  expect(chip.querySelectorAll("button")).toHaveLength(1);
  expect(toggle(chip).getAttribute("aria-expanded")).toBe("false");
  expect(figure(root)).toBeNull();
  await intersect();
  expect(requests()).toEqual([]);
});

it.each(["text", "button"] as const)(
  "opens and closes the card with one click on the chip %s",
  async (target) => {
    const root = await mount("[the fix](x-git-object:9c1cb40d)");
    const label = root.querySelector<HTMLElement>(
      ".git-commit-reference .task-link-title",
    )!;
    expect(label.textContent).toBe("9c1cb40 the fix");
    const control = target === "text" ? label : toggle(root);
    await click(control);
    expect(toggle(root).getAttribute("aria-expanded")).toBe("true");
    expect(figure(root)).not.toBeNull();
    await click(control);
    expect(toggle(root).getAttribute("aria-expanded")).toBe("false");
    expect(figure(root)).toBeNull();
  },
);

it.each([
  ["?repository=/r", "%2Fr", true],
  ["", "%2Fw", false],
] as const)(
  "automatically expands an embed with repository suffix %j",
  async (suffix, repository, showPath) => {
    fetchMock.mockResolvedValueOnce(Response.json(commit));
    const root = await mount(`![](x-git-object:9c1cb40d${suffix})`);
    expect(toggle(root).getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".task-link-title")?.textContent).toBe("9c1cb40");
    expect(figure(root)).not.toBeNull();
    expect(requests()).toEqual([]);
    await intersect();
    await waitForText(root, "Fix it");
    expect(requests()).toEqual([
      `/_/api/git-commit?tid=7&hash=9c1cb40d&repository=${repository}`,
    ]);
    const caption = figure(root)?.querySelector("figcaption");
    expect(caption?.textContent.trim().replace(/\s+/g, " ")).toBe(
      showPath ? `commit ${hash} · /r` : `commit ${hash}`,
    );
  },
);

it.each([
  {
    label: "1 file changed",
    files: [modified],
    total_files: 1,
    total_added: 3,
    total_deleted: 1,
    hasBar: true,
  },
  {
    label: "1 file changed",
    files: [{ ...modified, binary: true, added: 0, deleted: 0 }],
    total_files: 1,
    total_added: 0,
    total_deleted: 0,
    hasBar: false,
  },
  {
    label: "1002 files changed",
    files: [modified],
    total_files: 1002,
    total_added: 1002,
    total_deleted: 19,
    hasBar: true,
  },
])(
  "renders totals for $label ($total_added additions)",
  async ({ label, hasBar, ...stats }) => {
    const root = await loadCommit({ ...commit, ...stats });
    const header = root.querySelector(".git-diffstat-header")!;
    expect(header.firstElementChild?.textContent).toBe(label);
    expect(header.querySelector(".git-diffstat-added")?.textContent).toBe(
      `+${stats.total_added}`,
    );
    expect(header.querySelector(".git-diffstat-deleted")?.textContent).toBe(
      `−${stats.total_deleted}`,
    );
    expect(header.querySelector(".git-diffstat-bar") !== null).toBe(hasBar);
  },
);

it("renders changed-file summaries", async () => {
  const files: GitChangedFile[] = [
    { ...modified, status: "added", path: "new.ts" },
    modified,
    { ...modified, status: "deleted", path: "removed.ts" },
    { ...renamed, path: "renamed.ts" },
    { ...modified, status: "copied", old_path: "source.ts", path: "copy.ts" },
    { ...modified, status: "type_changed", path: "image.png", binary: true },
  ];
  const root = await loadCommit({
    ...commit,
    files,
    total_files: files.length + 2,
  });
  const listing = root.querySelector(".git-commit-files")!;
  expect(
    [...listing.querySelectorAll(".tool-subtitle-tag")].map(
      (tag) => tag.textContent,
    ),
  ).toEqual(["A", "M", "D", "R", "C", "T"]);
  expect(
    [...listing.querySelectorAll("code + .btn-copy + code")].map((source) => [
      source.previousElementSibling?.previousElementSibling?.textContent,
      source.textContent,
    ]),
  ).toEqual([
    ["renamed.ts", " ← old name.ts"],
    ["copy.ts", " ← source.ts"],
  ]);
  expect(listing.textContent).toMatch(/\+3\s*−1/);
  expect(listing.textContent).toMatch(/image\.png\s*binary/);
  expect(listing.textContent).toContain("… and 2 more");
});

it("places commit metadata between the subject and message, above the files", async () => {
  const root = await loadCommit({
    ...commit,
    files: [modified],
    total_files: 1,
  });
  const card = root.querySelector(".git-commit-card")!;
  const subject = card.firstElementChild;
  expect(subject?.textContent).toBe(commit.subject);
  const sections = Array.from(
    card.querySelectorAll(
      ".git-commit-metadata, .git-commit-message, .git-commit-files",
    ),
  );
  expect(sections.map((section) => section.className)).toEqual([
    expect.stringContaining("git-commit-metadata"),
    expect.stringContaining("git-commit-message"),
    expect.stringContaining("git-commit-files"),
  ]);
  expect(sections[1]?.textContent).toBe(commit.body);
});

it.each([
  ["single-parent commit", [parent]],
  ["merge commit", [parent, referencedHash]],
] as const)(
  "places expanded parents between metadata and the message for a %s",
  async (_kind, parents) => {
    const root = await loadCommit({
      ...commit,
      parents: [...parents],
      files: [modified],
      total_files: 1,
    });
    const card = root.querySelector(".git-commit-card")!;
    const metadata = card.querySelector(".git-commit-metadata")!;
    const chips = [...metadata.querySelectorAll(".git-commit-reference")];
    const shortHashes = parents.map((hash) => hash.slice(0, 7));
    expect(chips.map((chip) => chip.textContent)).toEqual(shortHashes);

    for (const chip of chips.reverse()) {
      await click(toggle(chip));
    }

    expect(
      [...card.children].flatMap((child) => {
        if (child === metadata) return ["metadata"];
        if (child.matches(".git-commit-subject")) return ["subject"];
        if (child.matches("figure.local-file-expansion")) {
          return [captionHash(child)?.textContent];
        }
        if (child.matches(".git-commit-message")) return ["message"];
        if (child.matches(".git-commit-files")) return ["files"];
        return [];
      }),
    ).toEqual(["subject", "metadata", ...parents, "message", "files"]);
  },
);

it("marks the commit card with the abbreviated hash for diff citations", async () => {
  const root = await loadCommit();
  expect(
    root
      .querySelector(".git-commit-card")
      ?.getAttribute("data-markdown-commit"),
  ).toBe("9c1cb40");
});

it("shows and copies the full canonical hash in the caption", async () => {
  const writeText = vi.fn().mockResolvedValue(undefined);
  vi.stubGlobal("navigator", { clipboard: { writeText } });
  const root = await loadCommit();
  const code = captionHash(figure(root)!);
  expect(code?.textContent).toBe(hash);
  const copy = code!.parentElement!.querySelector<HTMLButtonElement>(
    'button[title="Copy to clipboard"]',
  )!;
  await click(copy);
  expect(writeText).toHaveBeenCalledExactlyOnceWith(hash);
});

it("keeps the parent chip in metadata without repeating the commit hash or copy button", async () => {
  const root = await loadCommit({ ...commit, parents: [parent] });
  const metadata = root.querySelector(".git-commit-metadata")!;
  expect(metadata.textContent).not.toContain(hash.slice(0, 7));
  expect(metadata.querySelector(".btn-copy")).toBeNull();
  expect(metadata.querySelector(".git-commit-chip")?.textContent).toBe(
    parent.slice(0, 7),
  );
});

it("shows the author and distinct committer with compact dates", async () => {
  const committer = {
    name: "Grace",
    email: "grace@example.org",
    date: "2026-06-02T12:00:00+00:00",
  };
  const root = await loadCommit({ ...commit, committer });
  const metadata = root.querySelector(".git-commit-metadata");
  expect(metadata?.textContent).toMatch(/Ada.*Committer:.*Grace/);
  const times = Array.from(metadata?.querySelectorAll("time") ?? []);
  expect(times.map((time) => time.dateTime)).toEqual([
    author.date,
    committer.date,
  ]);
  expect(times.map((time) => time.title)).toEqual([
    author.date,
    committer.date,
  ]);
  expect(times.map((time) => time.textContent)).toEqual([
    "2026-06-01",
    "2026-06-02",
  ]);
});

it("labels a root commit and omits an identical committer", async () => {
  const root = await loadCommit();
  expect(figure(root)?.textContent).toContain("Root commit");
  expect(figure(root)?.textContent).not.toContain("Committer:");
});

it("shows both merge parents and opens a nested card against the resolved repository", async () => {
  const root = await loadCommit({
    ...commit,
    parents: [parent, referencedHash],
  });
  const card = figure(root)!;
  expect(card.textContent).toContain(
    "Changes against the first parent defaced",
  );
  const chips = [...card.querySelectorAll(".git-commit-reference")].filter(
    (chip) => !chip.closest(".git-commit-message"),
  );
  expect(chips.map((chip) => chip.textContent)).toEqual(["defaced", "abc1234"]);
  fetchMock.mockResolvedValueOnce(
    Response.json({ ...commit, hash: parent, subject: "Parent commit" }),
  );
  await click(chips[0]!.querySelector<HTMLElement>(".task-link-title")!);
  await intersect();
  const nested = figure(card)!;
  await waitForText(nested, "Parent commit");
  expect(captionHash(nested)?.textContent).toBe(parent);
  expect(requests().at(-1)).toBe(
    `/_/api/git-commit?tid=7&hash=${parent}&repository=%2Fr`,
  );
});

it("turns only resolved message hashes into expandable chips", async () => {
  const root = await loadCommit();
  const body = root.querySelector(".git-commit-message")!;
  expect(body.textContent).toBe(commit.body);
  const [chip] = body.querySelectorAll(".git-commit-reference");
  expect(body.querySelectorAll(".git-commit-reference")).toHaveLength(1);
  expect(chip?.textContent).toBe("abc1234");
  fetchMock.mockResolvedValueOnce(
    Response.json({
      ...commit,
      hash: referencedHash,
      body: "",
      subject: "Referenced commit",
    }),
  );
  await click(chip!.querySelector<HTMLElement>(".task-link-title")!);
  await intersect();
  await waitForText(figure(figure(root)!)!, "Referenced commit");
  expect(requests().at(-1)).toBe(
    `/_/api/git-commit?tid=7&hash=${referencedHash}&repository=%2Fr`,
  );
});

it.each([
  ["modified", modified, ""],
  ["renamed", renamed, "&old_path=old%20name.ts"],
  ["binary", { ...modified, binary: true }, ""],
] as const)(
  "fetches a %s row and renders text hunks with line numbers",
  async (_kind, file, oldPath) => {
    const root = await loadCommit({ ...commit, files: [file], total_files: 1 });
    const files = root.querySelector(".git-commit-files")!;
    expect(requests()).toHaveLength(1);
    const response = heldResponse(Response.json(textDiff));
    fetchMock.mockReturnValueOnce(response.pending);
    await click(toggle(files));
    expect(requests()).toHaveLength(1);
    await intersect();
    await response.deliver();
    await actPoll({
      description: "highlighted added and removed hunk rows",
      ready: () =>
        files.querySelector(".diff-added .diff-code:not(.syntax-code)") !==
          null &&
        files.querySelector(".diff-removed .diff-code:not(.syntax-code)") !==
          null,
    });
    expect(requests().slice(1)).toEqual([
      `/_/api/git-commit-file?tid=7&repository=%2Fr&commit=${hash}&path=src%2Fa%20b.ts&old_mode=100644&new_mode=100644&old_oid=${file.old_oid}&new_oid=${file.new_oid}${oldPath}`,
    ]);
    expect(files.querySelector(".diff-view .diff-removed")?.textContent).toBe(
      "7- before",
    );
    expect(files.querySelector(".diff-view .diff-added")?.textContent).toBe(
      "9+ after",
    );
  },
);

it.each([
  ["binary", { ...modified, binary: true }, "Binary file"],
  ["too_large", modified, "Diff too large"],
  [
    "no_content_change",
    { ...modified, new_mode: "100755" },
    "Mode changed 100644 → 100755",
  ],
  ["no_content_change", modified, "No content change"],
] as const)("renders a %s diff as %j", async (kind, file, notice) => {
  const root = await loadCommit({ ...commit, files: [file], total_files: 1 });
  const files = root.querySelector(".git-commit-files")!;
  fetchMock.mockResolvedValueOnce(
    Response.json({ kind, hunks: [] } satisfies GitFileDiff),
  );
  await click(toggle(files));
  await intersect();
  await waitForText(files, notice);
});

it("shows a lossy path without a diff toggle", async () => {
  const root = await loadCommit({
    ...commit,
    files: [{ ...modified, path: "lossy�.ts", path_lossy: true }],
    total_files: 1,
  });
  const files = root.querySelector(".git-commit-files")!;
  expect(files.textContent).toContain("lossy�.ts");
  expect(files.querySelector("button")).toBeNull();
});

it("shows the server's reason when an embedded commit is unavailable", async () => {
  fetchMock.mockResolvedValueOnce(
    new Response("/r: unknown object", { status: 422 }),
  );
  const root = await mount("![commit](x-git-object:9c1cb40d?repository=/r)");
  await intersect();
  await waitForText(figure(root)!, "Unavailable: /r: unknown object");
});

it.each([
  [null, "x-git-object:9c1cb40d", "the working directory is not known"],
  [
    { webUrl: new URL("https://h/") },
    "x-git-object:9c1cb40d",
    "git objects resolve only in local documents",
  ],
  [context, "x-git-object:xyz", "invalid commit hash"],
] as const)(
  "renders an inert embed for base %j and destination %s",
  async (base, uri, reason) => {
    vi.stubGlobal("IntersectionObserver", vi.fn());
    const root = await mount(`![commit](${uri})`, base);
    const inert = root.querySelector("span.local-file-link-inert");
    expect(inert?.textContent).toBe("commit");
    expect(inert?.getAttribute("title")).toContain(reason);
    expect(root.querySelector("button")).toBeNull();
    expect(figure(root)).toBeNull();
    expect(IntersectionObserver).not.toHaveBeenCalled();
    expect(requests()).toEqual([]);
  },
);

it("keeps a valid git link inert when no local file access is available", async () => {
  vi.stubGlobal("IntersectionObserver", vi.fn());
  const uri = "x-git-object:9c1cb40d?repository=/r";
  const root = await mount(`[9c1cb40d](${uri})`, null);
  const inert = root.querySelector("span.local-file-link-inert");
  expect(inert?.getAttribute("title")).toBe(`${uri} (not available here)`);
  expect(root.querySelector("button")).toBeNull();
  expect(figure(root)).toBeNull();
  expect(IntersectionObserver).not.toHaveBeenCalled();
  expect(requests()).toEqual([]);
});

function quote(start: Node, end: Node) {
  const range = document.createRange();
  range.setStart(start, 0);
  range.setEnd(end, end.textContent!.length);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);
  return fragment.textContent;
}

it("preserves exact Markdown when quoting across an expanded chip", async () => {
  const link =
    "[**the fix**](x-git-object:9c1cb40d?repository=%2Ffirst&repository=%2Fsecond)";
  const source = `Before ${link} after.`;
  const root = await mount(source);
  const paragraph = root.querySelector("p")!;
  expect(
    paragraph
      .querySelector(".git-commit-reference")
      ?.getAttribute("data-markdown"),
  ).toBe(link);
  await click(toggle(paragraph));
  expect(figure(root)?.getAttribute("data-markdown")).toBe("");
  expect(
    paragraph
      .querySelector(".local-file-link-controls")
      ?.getAttribute("data-markdown"),
  ).toBe("");
  expect(quote(paragraph.firstChild!, paragraph.lastChild!)).toBe(source);
});

it("quotes a paragraph split by an expanded embed as one source block", async () => {
  const source = "Before ![commit](x-git-object:9c1cb40d)\nAfter.";
  const root = await mount(source);
  const [first, last] = root.querySelectorAll(".markdown > p");
  expect(
    first?.nextElementSibling?.matches("figure.local-file-expansion"),
  ).toBe(true);
  expect(quote(first!.firstChild!, last!.lastChild!)).toBe(source);
});

it("preserves web navigation and detaches the toggle for a nested commit embed", async () => {
  const root = await mount("[![c](x-git-object:abcd)](https://h)");
  const anchor = root.querySelector<HTMLAnchorElement>("p a")!;
  expect(anchor.href).toBe("https://h/");
  expect(anchor.querySelector(".git-commit-reference")?.textContent).toBe(
    "abcd c",
  );
  expect(anchor.querySelector("button")).toBeNull();
  const detached = toggle(anchor.nextElementSibling!);
  expect(detached.getAttribute("aria-expanded")).toBe("true");

  const event = new MouseEvent("click", { bubbles: true, cancelable: true });
  const label = anchor.querySelector<HTMLElement>(".task-link-title")!;
  await act(() => {
    label.dispatchEvent(event);
  });
  expect(event.defaultPrevented).toBe(false);
  expect(figure(root)).not.toBeNull();

  await click(detached);
  expect(detached.getAttribute("aria-expanded")).toBe("false");
  expect(figure(root)).toBeNull();
});

it("calls the chip toggle once per button click", async () => {
  const toggleSpy = vi.fn();
  const root = await mountRenderer(
    <GitSubjectBatchProvider>
      <GitCommitChip
        reference={{ hash: "abcd", repositories: ["/w"] }}
        written={{ text: "commit" }}
        expanded={false}
        toggle={toggleSpy}
      />
    </GitSubjectBatchProvider>,
  );
  await click(toggle(root));
  expect(toggleSpy).toHaveBeenCalledTimes(1);
});

it.each([
  [
    "[![inner](x-git-object:beef)](x-git-object:abcd)",
    ".git-commit-chip .git-commit-chip .task-link-title",
    0,
  ],
  [
    "[![inner](/w/image.png)](x-git-object:abcd)",
    ".git-commit-chip a.local-file-link-label",
    0,
  ],
  [
    "[![inner](x-git-object:beef)](/w/file.txt)",
    "a.local-file-link-label .git-commit-chip .task-link-title",
    1,
  ],
])(
  "keeps a nested label click within its own control for %s",
  async (source, selector, panels) => {
    const root = await mount(source);
    expect(root.querySelectorAll("figure")).toHaveLength(1);
    await click(root.querySelector<HTMLElement>(selector)!);
    expect(root.querySelectorAll("figure")).toHaveLength(panels);
    expect(root.querySelector("button[aria-expanded=false]")).not.toBeNull();
  },
);

it("toggles a standalone commit embed with its text", async () => {
  const root = await mount("![embedded](x-git-object:abcd)");
  const label = root.querySelector<HTMLElement>(".task-link-title")!;
  await click(label);
  expect(figure(root)).toBeNull();
  await click(label);
  expect(figure(root)).not.toBeNull();
});
