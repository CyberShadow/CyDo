// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type {
  GitCommitView,
  GitCommitSubjectsRequest,
} from "../generated/protocol";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

const roots = ownedRoots();
const context = {
  tid: 7,
  baseDir: "/w",
  ancestorPaths: [],
  openInFileViewer: vi.fn<(path: string) => void>(),
};
const fetchMock = vi.fn<typeof fetch>();
const hash = "9c1cb40d" + "a".repeat(32);
const endpoint = "/_/api/git-commit-subjects?tid=7";
let observed: ReturnType<typeof stubIntersectionObserver>;

beforeEach(() => {
  observed = stubIntersectionObserver();
  fetchMock.mockReset();
  vi.stubGlobal("fetch", fetchMock);
});

afterEach(() => vi.unstubAllGlobals());

function renderMessage(
  root: HTMLDivElement,
  text: string,
  documentMode = false,
) {
  return act(() => {
    roots.render(
      <LocalFileContext.Provider value={context}>
        <Markdown
          text={text}
          enableSourceToggle={false}
          documentMode={documentMode}
        />
      </LocalFileContext.Provider>,
      root,
    );
  });
}

async function mount(text: string, documentMode = false) {
  const root = roots.create();
  await renderMessage(root, text, documentMode);
  return root;
}

function chip(root: ParentNode) {
  return root.querySelector<HTMLElement>(".git-commit-chip")!;
}

function intersect(element: Element) {
  return act(() => {
    observed.get(element)!(true);
  });
}

function waitForTitle(element: HTMLElement, title: string) {
  return actPoll({
    description: `commit chip title ${JSON.stringify(title)}`,
    steps: 100,
    ready: () => element.title === title,
  });
}

function subjectRequests() {
  return fetchMock.mock.calls
    .filter(([url]) => url === endpoint)
    .map(
      ([, init]) =>
        (JSON.parse(init?.body as string) as GitCommitSubjectsRequest)
          .references,
    );
}

it("keeps a full hash label abbreviated after resolving its commit subject", async () => {
  let resolveSubject!: (response: Response) => void;
  fetchMock.mockReturnValueOnce(
    new Promise<Response>((resolve) => {
      resolveSubject = resolve;
    }),
  );
  const root = await mount(`[${hash}](x-git-object:${hash})`);
  const element = chip(root);
  const label = element.querySelector(".task-link-title")!;
  const abbrev = hash.slice(0, 7);
  await intersect(element);
  await actPoll({
    description: "the pending commit subject request",
    steps: 100,
    ready: () => subjectRequests().length === 1,
  });
  expect(label.textContent).toBe(abbrev);
  expect(element.title).toBe(hash);

  resolveSubject(
    Response.json({
      results: [
        { status: "resolved", hash, repository: "/w", subject: "Fix it" },
      ],
    }),
  );
  await waitForTitle(element, `${hash} · Fix it`);
  expect(label.textContent).toBe(abbrev);
  expect(label.querySelector(":scope > code")?.textContent).toBe(abbrev);
});

it("shows the short hash before a formatted authored label", async () => {
  const description =
    "An authored commit description longer than thirty-two characters";
  fetchMock.mockResolvedValueOnce(
    Response.json({
      results: [
        { status: "resolved", hash, repository: "/w", subject: "Fix it" },
      ],
    }),
  );
  const root = await mount(`[**${description}**](x-git-object:${hash})`);
  const element = chip(root);
  await intersect(element);
  await waitForTitle(element, `${hash} · Fix it\n${description}`);
  const label = element.querySelector(".task-link-title")!;
  expect(label.querySelector("strong")?.textContent).toBe(description);
  expect(label.textContent).toBe(`9c1cb40 ${description}`);
  expect(label.firstElementChild?.matches("code")).toBe(true);
  expect(label.firstElementChild?.textContent).toBe("9c1cb40");
});

it.each([
  ["9c1cb40d", "Fix it", "9c1cb40"],
  ["the fix", "Fix it", "9c1cb40 the fix"],
  ["9", "Fix it", "9c1cb40 9"],
  ["9c1c", "Fix it", "9c1cb40"],
  ["9c1cb40d", "", "9c1cb40"],
  ["", "Fix it", "9c1cb40"],
] as const)(
  "presents label %j with subject %j",
  async (label, subject, text) => {
    fetchMock.mockResolvedValueOnce(
      Response.json({
        results: [{ status: "resolved", hash, repository: "/w", subject }],
      }),
    );
    const root = await mount(`[${label}](x-git-object:9c1cb40d)`);
    const element = chip(root);
    await intersect(element);
    const tooltip = subject ? `${hash} · ${subject}` : hash;
    await waitForTitle(
      element,
      text.includes(" ") ? `${tooltip}\n${label}` : tooltip,
    );
    expect(element.querySelector(".task-link-title")?.textContent).toBe(text);
    expect(element.querySelector("button[aria-expanded=false]")).not.toBeNull();
  },
);

it.each([
  ["not_found", "/w: unknown object"],
  ["ambiguous", "More than one matching commit"],
] as const)(
  "makes a %s commit chip inert and shows the reason",
  async (status, reason) => {
    fetchMock.mockResolvedValueOnce(
      Response.json({ results: [{ status, reason }] }),
    );
    const root = await mount("[the fix](x-git-object:9c1cb40d)");
    const element = chip(root);
    await intersect(element);
    await waitForTitle(element, reason);

    expect(element.classList.contains("local-file-link-inert")).toBe(true);
    expect(element.querySelector("button")).toBeNull();
    await act(() => {
      element.click();
    });
    expect(root.querySelector("figure")).toBeNull();
  },
);

it("removes the detached toggle when the anchor's only observed commit chip becomes unresolved", async () => {
  const reason = "Git unavailable";
  fetchMock.mockResolvedValueOnce(new Response(reason, { status: 422 }));
  const root = await mount("[![c](x-git-object:abcd)](https://h)");
  const anchor = root.querySelector<HTMLAnchorElement>("p a")!;
  const element = chip(anchor);
  expect(anchor.href).toBe("https://h/");
  expect(anchor.querySelector("button")).toBeNull();
  expect(
    anchor.parentElement?.querySelectorAll("button[aria-expanded=true]"),
  ).toHaveLength(1);
  expect([...observed.keys()].filter((target) => target.closest("p"))).toEqual([
    element,
  ]);
  expect(subjectRequests()).toEqual([]);

  await intersect(element);
  await waitForTitle(element, reason);

  expect(subjectRequests()).toEqual([[{ hash: "abcd", repositories: ["/w"] }]]);
  expect(element.classList.contains("local-file-link-inert")).toBe(true);
  expect(anchor.parentElement?.querySelector("button")).toBeNull();
  expect(anchor.href).toBe("https://h/");
});

it("batches one message independently and reuses its results when text is appended", async () => {
  const source =
    "[one](x-git-object:abcd) [again](x-git-object:abcd) [two](x-git-object:beef) [three](x-git-object:cafe) [file](./file.txt)";
  const first = await mount(source);
  const second = await mount("[other](x-git-object:abcd)");
  const result = { status: "resolved", hash, repository: "/w" };
  fetchMock.mockResolvedValueOnce(
    Response.json({ results: [result, result, result] }),
  );
  fetchMock.mockResolvedValueOnce(
    Response.json({ results: [{ ...result, subject: "Other message" }] }),
  );
  expect(subjectRequests()).toEqual([]);

  await intersect(chip(first));
  await waitForTitle(chip(first), `${hash}\none`);
  expect(subjectRequests()).toEqual([
    ["abcd", "beef", "cafe"].map((hash) => ({ hash, repositories: ["/w"] })),
  ]);
  expect(chip(second).title).toBe("x-git-object:abcd\nother");

  await renderMessage(first, source + " appended");
  expect(chip(first).title).toBe(`${hash}\none`);
  expect(observed.has(chip(first))).toBe(false);
  expect(subjectRequests()).toHaveLength(1);

  await intersect(chip(second));
  await waitForTitle(chip(second), `${hash} · Other message\nother`);
  expect(subjectRequests()).toHaveLength(2);
  expect(subjectRequests()[1]).toEqual([
    { hash: "abcd", repositories: ["/w"] },
  ]);
});

it("does not toggle the enclosing commit when an inert nested chip is clicked", async () => {
  const root = await mount("[![inner](x-git-object:beef)](x-git-object:abcd)");
  const inner = chip(chip(root));
  fetchMock.mockImplementationOnce(() =>
    Promise.resolve(
      Response.json({
        results: subjectRequests()[0]!.map(({ hash }) =>
          hash === "beef"
            ? { status: "not_found", reason: "Missing" }
            : {
                status: "resolved",
                hash: hash.padEnd(40, "0"),
                repository: "/w",
              },
        ),
      }),
    ),
  );
  await intersect(inner);
  await waitForTitle(inner, "Missing");
  await act(() => {
    inner.querySelector<HTMLElement>(".task-link-title")!.click();
  });
  expect(root.querySelectorAll("figure")).toHaveLength(1);
  expect(
    chip(root).querySelector("button")?.getAttribute("aria-expanded"),
  ).toBe("false");
});

it("batches deduplicated parent and message references separately from the message", async () => {
  const parent = "beef".padEnd(40, "0");
  const other = "cafe".padEnd(40, "0");
  const author = {
    name: "Ada",
    email: "ada@example.org",
    date: "2026-06-01T12:00:00+00:00",
  };
  const view: GitCommitView = {
    repository: "/resolved",
    hash,
    parents: [parent, parent],
    author,
    committer: author,
    subject: "Fix",
    body: `Follow ${parent} and ${other} and ${other}.`,
    message_references: [
      { text: parent, hash: parent },
      { text: other, hash: other },
      { text: other, hash: other },
    ],
    files: [],
    total_files: 0,
    total_added: 0,
    total_deleted: 0,
  };
  const root = await mount(
    "![change](x-git-object:9c1cb40d) [off screen](x-git-object:1234)",
  );
  fetchMock.mockResolvedValueOnce(Response.json(view));
  const card = root.querySelector("figure")!;
  await intersect(card.querySelector(".local-file-expansion-body")!);
  await actPoll({
    description: "commit card chips",
    steps: 100,
    ready: () => card.querySelectorAll(".git-commit-chip").length === 5,
  });

  fetchMock.mockResolvedValueOnce(
    Response.json({
      results: [parent, other].map((hash) => ({
        status: "resolved",
        hash,
        repository: view.repository,
        subject: "Earlier change",
      })),
    }),
  );
  await intersect(chip(card));
  await waitForTitle(chip(card), `${parent} · Earlier change`);
  expect(chip(card).querySelector(".task-link-title")?.textContent).toBe(
    parent.slice(0, 7),
  );
  expect(subjectRequests()).toEqual([
    [parent, other].map((hash) => ({ hash, repositories: [view.repository] })),
  ]);

  fetchMock.mockResolvedValueOnce(
    Response.json({
      results: [
        { status: "resolved", hash, repository: view.repository },
        { status: "not_found", reason: "Missing" },
      ],
    }),
  );
  await intersect(chip(root));
  await waitForTitle(chip(root), `${hash}\nchange`);
  expect(subjectRequests()).toEqual([
    [parent, other].map((hash) => ({ hash, repositories: [view.repository] })),
    ["9c1cb40d", "1234"].map((hash) => ({ hash, repositories: ["/w"] })),
  ]);
});

it("resolves and expands commit and directory links in a raw HTML paragraph", async () => {
  const author = {
    name: "Ada",
    email: "ada@example.org",
    date: "2026-06-01T12:00:00+00:00",
  };
  const view: GitCommitView = {
    repository: "/w",
    hash,
    parents: [],
    author,
    committer: author,
    subject: "Fix it",
    body: "",
    message_references: [],
    files: [],
    total_files: 0,
    total_added: 0,
    total_deleted: 0,
  };
  const root = await mount(
    `<p><a href="x-git-object:${hash}">${hash}</a> <a href="./docs/">docs</a></p>`,
    true,
  );
  const paragraph = root.querySelector("p")!;
  const commit = chip(paragraph);
  fetchMock.mockResolvedValueOnce(
    Response.json({
      results: [
        { status: "resolved", hash, repository: "/w", subject: view.subject },
      ],
    }),
  );
  await intersect(commit);
  await waitForTitle(commit, `${hash} · Fix it`);
  expect(subjectRequests()).toEqual([[{ hash, repositories: ["/w"] }]]);

  fetchMock.mockResolvedValueOnce(Response.json(view));
  await act(() => {
    commit.querySelector<HTMLElement>(".task-link-title")!.click();
  });
  await intersect(
    root.querySelector(".git-commit-expansion .local-file-expansion-body")!,
  );
  await actPoll({
    description: "the commit card",
    steps: 100,
    ready: () =>
      root.querySelector(".git-commit-card")?.textContent.includes("Fix it") ===
      true,
  });

  fetchMock.mockResolvedValueOnce(
    Response.json({ entries: [{ name: "readme.md", kind: "file" }], total: 1 }),
  );
  await act(() => {
    paragraph
      .querySelector<HTMLButtonElement>('button[aria-label="Expand /w/docs"]')!
      .click();
  });
  await intersect(
    root.querySelector(
      ".local-file-expansion:not(.git-commit-expansion) .source-loading",
    )!.parentElement!,
  );
  await actPoll({
    description: "the directory listing",
    steps: 100,
    ready: () =>
      root
        .querySelector(".directory-listing")
        ?.textContent.includes("readme.md") === true,
  });
  expect(fetchMock).toHaveBeenLastCalledWith(
    "/_/api/live-file?tid=7&path=%2Fw%2Fdocs",
    expect.anything(),
  );
});
