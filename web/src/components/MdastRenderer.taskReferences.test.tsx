// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { actPoll, ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type TaskState } from "../types";
import {
  extractFragment,
  insertMarkdownSyntax,
} from "../vendor/quote-selection/markdown";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";

const roots = ownedRoots();
const context = {
  tid: 7,
  baseDir: "/w",
  ancestorPaths: [],
  openInFileViewer() {},
};
const title = "Investigate the widget";
const runningTask = {
  ...makeTaskState(7, true, false, title),
  isProcessing: true,
};
const chipSelector =
  'a.task-link.task-link-chip[data-testid="markdown-task-reference"]';
const fileControls =
  'button[aria-expanded], button[aria-label$=" in the file viewer"]';

beforeEach(() => {
  vi.stubGlobal("CSS", { escape: (value: string) => value });
  vi.stubGlobal(
    "fetch",
    vi.fn<typeof fetch>(() => new Promise(() => {})),
  );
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

async function mount(text: string, withLocalFiles = true) {
  const root = roots.create();

  function publish(task: TaskState) {
    const markdown = <Markdown text={text} enableSourceToggle={false} />;
    const content = withLocalFiles ? (
      <LocalFileContext.Provider value={context}>
        {markdown}
      </LocalFileContext.Provider>
    ) : (
      markdown
    );

    return act(() => {
      roots.render(
        withTaskLinks(content, {
          tasks: new Map([["7", task]]),
          getTaskHref: (id) => `#task/${id}`,
        }),
        root,
      );
    });
  }

  await publish(runningTask);
  return { root, publish };
}

it("renders a bare task reference with the live title, status and destination", async () => {
  const { root } = await mount("See [7](/task/7).");
  const chips = root.querySelectorAll<HTMLAnchorElement>(chipSelector);
  expect(chips).toHaveLength(1);
  const chip = chips[0]!;
  expect(chip.parentElement?.matches("span.markdown-task-reference")).toBe(
    true,
  );
  expect(chip.getAttribute("href")).toBe("#task/7");
  expect(chip.getAttribute("data-markdown-destination")).toBe("/task/7");
  expect(chip.title).toBe(title);
  expect(chip.querySelector(".task-link-title")?.textContent).toBe(title);
  expect(chip.querySelector(".task-link-status")?.textContent).toBe("Running");
  expect(root.querySelector(".markdown-task-reference-label")).toBeNull();
  expect(
    root.querySelector(".local-file-link, .local-file-expansion"),
  ).toBeNull();
  expect(root.querySelector(fileControls)).toBeNull();
});

it("keeps inline formatting in a custom label before the live task chip", async () => {
  const { root } = await mount(
    '[the *implementer* `x`](/task/7 "Ignored title")',
  );
  const label = root.querySelector("span.markdown-task-reference-label")!;
  expect(label.textContent).toBe("the implementer x");
  expect(label.querySelector("em")?.textContent).toBe("implementer");
  expect(label.querySelector("code")?.textContent).toBe("x");
  const chip = root.querySelector<HTMLAnchorElement>(chipSelector)!;
  expect(label.nextElementSibling).toBe(chip);
  expect(chip.title).toBe(title);
  expect(chip.querySelector(".task-link-title")?.textContent).toBe(title);
});

it.each([
  ["#7", "#7", null],
  ["**7**", "7", "strong"],
  ["`7`", "7", "code"],
  ["Task 7", "Task 7", null],
])("uses %s as a custom label", async (text, expected, tag) => {
  const { root } = await mount(`[${text}](/task/7)`);
  const label = root.querySelector(".markdown-task-reference-label");
  expect(label?.textContent).toBe(expected);
  if (tag) expect(label?.querySelector(tag)?.textContent).toBe(expected);
});

it("shows the fallback title without a status for an unknown task", async () => {
  const { root } = await mount("[900](/task/900)");
  const chip = root.querySelector(chipSelector)!;
  expect(chip.querySelector(".task-link-title")?.textContent).toBe("Task #900");
  expect(chip.querySelector(".task-link-status")).toBeNull();
});

it("renders a chip for each reference to the same task", async () => {
  const { root } = await mount("[7](/task/7) and [7](/task/7).");
  expect(root.querySelectorAll(`p ${chipSelector}`)).toHaveLength(2);
});

it.each([
  ["a heading", "## [7](/task/7)", "h2"],
  ["strong emphasis", "**[7](/task/7)**", "strong"],
  ["emphasis", "*[7](/task/7)*", "em"],
  ["a table cell", "| Task |\n| --- |\n| [7](/task/7) |", "td"],
  ["a list item", "- [7](/task/7)", "li"],
  ["a task-list item", "- [ ] [7](/task/7)", "li.task-list-item"],
  ["a blockquote", "> [7](/task/7)", "blockquote"],
])("renders the chip inside %s", async (_name, text, host) => {
  const { root } = await mount(text);
  expect(root.querySelector(`${host} ${chipSelector}`)).not.toBeNull();
});

it("renders inline code beside a task chip", async () => {
  const { root } = await mount("`check` [7](/task/7)");
  expect(root.querySelector("p > code")?.textContent).toBe("check");
  expect(
    root.querySelector(`p > code + span > ${chipSelector}`),
  ).not.toBeNull();
});

it("keeps file controls on the file link in a mixed paragraph", async () => {
  const { root } = await mount("See [notes](/w/a.md) and [7](/task/7).");
  expect(root.querySelector(chipSelector)).not.toBeNull();
  expect(root.querySelectorAll(".local-file-link")).toHaveLength(1);
  expect(
    Array.from(root.querySelectorAll(fileControls), (button) =>
      button.getAttribute("aria-label"),
    ),
  ).toEqual(["Open /w/a.md in the file viewer", "Expand /w/a.md"]);
  expect(
    root.querySelector(".markdown-task-reference")?.querySelector(fileControls),
  ).toBeNull();
});

it("renders the chip without local file access", async () => {
  const { root } = await mount("[7](/task/7)", false);
  expect(root.querySelector(chipSelector)).not.toBeNull();
  expect(root.querySelector(".local-file-link")).toBeNull();
});

it("renders a task URL used as an image source as a plain image", async () => {
  const { root } = await mount("![x](/task/7)");
  expect(root.querySelector("img")?.getAttribute("src")).toBe("/task/7");
  expect(root.querySelector(chipSelector)).toBeNull();
  expect(
    root.querySelector(".local-file-link, .local-file-expansion"),
  ).toBeNull();
  expect(root.querySelector(fileControls)).toBeNull();
});

it("updates the same chip when task context changes behind memoized Markdown", async () => {
  const { root, publish } = await mount("[7](/task/7)");
  const chip = root.querySelector<HTMLAnchorElement>(chipSelector)!;
  expect(chip.querySelector(".task-link-status")?.textContent).toBe("Running");

  const newTitle = "Widget investigation";
  await publish({
    ...runningTask,
    title: newTitle,
    alive: false,
    isProcessing: false,
    status: "completed",
  });

  expect(root.querySelector(chipSelector)).toBe(chip);
  expect(chip.querySelector(".task-link-status")?.textContent).toBe("Done");
  expect(chip.querySelector(".task-link-title")?.textContent).toBe(newTitle);
  expect(chip.title).toBe(newTitle);
});

it("renders the label of a task link nested in a web link", async () => {
  const { root } = await mount("[[7](/task/7)](https://example.com)");
  const anchors = root.querySelectorAll("a");
  expect(anchors).toHaveLength(1);
  expect(anchors[0]?.getAttribute("href")).toBe("https://example.com/");
  expect(anchors[0]?.textContent).toBe("7");
  expect(root.querySelector(".task-link")).toBeNull();
});

it.each([
  "[42](/task/42)",
  '[follow-up](/task/42 "work item")',
  '[the *implementer* `x`](/task/42 "work item")',
])("annotates a task chip with %s", async (source) => {
  const { root } = await mount(`See ${source}.`);
  expect(
    root
      .querySelector("span.markdown-task-reference")
      ?.getAttribute("data-markdown"),
  ).toBe(source);
});

it("quotes whole widgets in a partial paragraph without their interface or preview text", async () => {
  vi.mocked(fetch).mockResolvedValueOnce(new Response("Private preview body"));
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
  const { root } = await mount(
    'Skip Keep [7](/task/7) and [log.txt](./log.txt "Run output").',
  );
  await act(() => {
    root
      .querySelector<HTMLButtonElement>('button[aria-expanded="false"]')!
      .click();
  });
  const preview = root.querySelector("figure.local-file-expansion")!;
  await actPoll({
    description: "the expanded log preview text",
    ready: () => preview.textContent.includes("Private preview body"),
  });

  const range = document.createRange();
  range.setStart(root.querySelector(".markdown > p")!.firstChild!, 5);
  range.setEndAfter(preview);
  const fragment = extractFragment(range, "");
  insertMarkdownSyntax(fragment);

  expect(fragment.textContent).toBe(
    'Keep [7](/task/7) and [log.txt](./log.txt "Run output").',
  );
});
