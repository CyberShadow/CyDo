/** @vitest-environment jsdom */

import { withTaskLinks } from "../test-support/taskLinks";

import { OverlayProvider } from "../overlay";
import { options, render } from "preact";
import { act } from "preact/test-utils";
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { makeTaskState, type TaskState } from "../types";
import { compareTasksByAttention, type TaskWithTid } from "../taskAttention";
import type { ScopeContext } from "../taskScope";
import { SearchPopup, selectSearchResults } from "./SearchPopup";

function makeTasks(
  count: number,
  options: {
    tid?: (index: number) => number;
    parentTid?: (index: number) => number | undefined;
    title?: (index: number) => string;
  } = {},
): Map<string, TaskState> {
  return new Map(
    Array.from({ length: count }, (_, index) => {
      const tid = options.tid?.(index) ?? index + 1;
      const task = {
        ...makeTaskState(
          tid,
          false,
          false,
          options.title?.(index) ?? `Task ${tid}`,
        ),
        uuid: `task-${tid}`,
        lastActive: index,
        parentTid: options.parentTid?.(index),
      };
      return [task.uuid, task];
    }),
  );
}

const projectContext: ScopeContext = {
  workspace: "work",
  projectPath: "/project",
  workspaceProjectPaths: ["/project", "/sibling"],
};

const scopedTask = (
  tid: number,
  overrides: Partial<TaskWithTid> = {},
): TaskWithTid & { hasMessages: boolean } => ({
  ...makeTaskState(tid),
  tid,
  hasMessages: false,
  title: "Review 42",
  workspace: "work",
  projectPath: "/project",
  ...overrides,
});

const scopedTasks = () => [
  scopedTask(1),
  scopedTask(2, { projectPath: "/sibling" }),
  scopedTask(3, { workspace: "", projectPath: "/sibling" }),
  scopedTask(4, { workspace: "other" }),
];

const taskMap = (...tasks: TaskWithTid[]) =>
  new Map(tasks.map((task) => [task.uuid, task]));

describe("selectSearchResults", () => {
  it("pins an exact ID even when archive, sub-task and project filters all exclude it", () => {
    const exact = scopedTask(42, {
      archived: true,
      parentTid: 1,
      workspace: "other",
    });
    const asking = scopedTask(1, { hasPendingQuestion: true });
    const attention = scopedTask(2, { needsAttention: true });
    const tasks = [exact, asking, attention].sort(compareTasksByAttention);
    const filters = {
      includeArchived: false,
      includeSubtasks: false,
      scope: "project",
      context: projectContext,
    } as const;

    expect(selectSearchResults(tasks, { ...filters, query: "42" })).toEqual({
      shown: [exact, asking, attention],
      hiddenCount: 0,
    });
  });

  it.each([
    { scope: "project", context: null },
    { scope: "workspace", context: null },
    { scope: "project", context: { ...projectContext, projectPath: null } },
  ] as const)(
    "rejects an invalid $scope context ($context)",
    ({ scope, context }) => {
      expect(() =>
        selectSearchResults([], {
          query: "",
          includeArchived: false,
          includeSubtasks: false,
          scope,
          context,
        }),
      ).toThrow();
    },
  );
});

describe("SearchPopup", () => {
  const roots = ownedRoots();
  let container: HTMLDivElement;
  let scrollIntoView: PropertyDescriptor | undefined;

  const mount = (
    tasks: Map<string, TaskState>,
    tasksLoaded: boolean,
    scopeContext: ScopeContext | null = null,
    inputDraftTids = new Set<number>(),
  ) => {
    const onSelect = vi.fn();
    const onClose = vi.fn();
    roots.render(
      withTaskLinks(
        <OverlayProvider>
          <SearchPopup
            readInputDraft={() => ""}
            tasksLoaded={tasksLoaded}
            scopeContext={scopeContext}
            onSelect={onSelect}
            onClose={onClose}
            getTaskHref={(tid) => `/task/${tid}`}
          />
        </OverlayProvider>,
        {
          taskTypesFor: ({ workspace, projectPath }) => [
            { name: "plan", icon: "plan-mode", allowed_agents: ["agent"] },
            ...(workspace === "work" && projectPath === "/proj"
              ? [
                  {
                    name: "flaky_investigator",
                    icon: "bug",
                    allowed_agents: ["agent"],
                  },
                ]
              : []),
          ],
          tasks: new Map(
            [...tasks].map(([uuid, task]) => [
              uuid,
              {
                ...task,
                ordinaryDraftPresent:
                  task.tid !== null && inputDraftTids.has(task.tid),
              },
            ]),
          ),
        },
      ),
      container,
    );
    return { onSelect, onClose };
  };

  const searchInput = () =>
    container.querySelector<HTMLInputElement>(".search-input")!;
  const option = (label: string) =>
    Array.from(
      container.querySelectorAll<HTMLInputElement>('input[type="checkbox"]'),
    ).find((input) =>
      Array.from(input.labels!).some((element) =>
        element.textContent.includes(label),
      ),
    )!;
  const subtasksCheckbox = () => option("Include sub-tasks");
  const archivedCheckbox = () => option("Include archived");
  const scopeGroup = () =>
    container.querySelector('[aria-label="Search scope"]');
  const scopeButton = (label: string) =>
    Array.from(
      scopeGroup()!.querySelectorAll<HTMLButtonElement>("button"),
    ).find((button) => button.textContent === label)!;
  const row = (tid: number) =>
    container.querySelector(`.search-result-item[href="/task/${tid}"]`)!;
  const resultLinks = () =>
    Array.from(container.querySelectorAll(".search-result-item"), (row) =>
      row.getAttribute("href"),
    );
  const selectedLink = () =>
    container
      .querySelector(".search-result-item.selected")
      ?.getAttribute("href");
  const overflow = () => container.querySelector<HTMLElement>(".search-more");

  const search = (query: string) => {
    void act(() => {
      const input = searchInput();
      input.value = query;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
  };

  const keydown = (
    key: string,
    modifiers: KeyboardEventInit = {},
    target: HTMLElement = searchInput(),
  ) => {
    const event = new KeyboardEvent("keydown", {
      key,
      bubbles: true,
      cancelable: true,
      ...modifiers,
    });
    void act(() => {
      target.dispatchEvent(event);
    });
    return event;
  };

  const parentAndChild = (childTid = 2) =>
    makeTasks(2, {
      tid: (index) => (index === 0 ? 1 : childTid),
      parentTid: (index) => (index === 0 ? undefined : 1),
    });

  beforeEach(() => {
    localStorage.clear();
    scrollIntoView = Object.getOwnPropertyDescriptor(
      HTMLElement.prototype,
      "scrollIntoView",
    );
    Object.defineProperty(HTMLElement.prototype, "scrollIntoView", {
      configurable: true,
      value: () => {},
    });
    container = roots.create();
  });

  afterEach(() => {
    if (scrollIntoView) {
      Object.defineProperty(
        HTMLElement.prototype,
        "scrollIntoView",
        scrollIntoView,
      );
    } else {
      delete (HTMLElement.prototype as { scrollIntoView?: unknown })
        .scrollIntoView;
    }
  });

  it("consumes Escape before it reaches document keydown listeners", ({
    onTestFinished,
  }) => {
    const { onClose } = mount(new Map(), true);
    const onDocumentKeyDown = vi.fn();
    document.addEventListener("keydown", onDocumentKeyDown);
    onTestFinished(() => {
      document.removeEventListener("keydown", onDocumentKeyDown);
    });

    keydown("Escape");

    expect(onClose).toHaveBeenCalledTimes(1);
    expect(onDocumentKeyDown).not.toHaveBeenCalled();
  });

  it.each(["body", "dialog"])(
    "consumes Escape from the %s after the search input loses focus",
    (target) => {
      const { onClose } = mount(new Map(), true);
      const listener = vi.fn();
      document.addEventListener("keydown", listener);
      onTestFinished(() => {
        document.removeEventListener("keydown", listener);
      });

      const dialog = container.querySelector("dialog")!;
      searchInput().blur();
      expect(document.activeElement).toBe(document.body);
      keydown("Escape", {}, target === "body" ? document.body : dialog);

      expect(onClose).toHaveBeenCalledOnce();
      expect(listener).not.toHaveBeenCalled();
    },
  );

  it("puts the search controls and results inside the named modal dialog", ({
    onTestFinished,
  }) => {
    const showModal = vi.spyOn(HTMLDialogElement.prototype, "showModal");
    onTestFinished(() => {
      showModal.mockRestore();
    });
    mount(taskMap(...scopedTasks()), true, projectContext);

    const dialog = container.querySelector("dialog")!;
    expect(dialog.open).toBe(true);
    expect(showModal).toHaveBeenCalledOnce();
    expect(showModal.mock.contexts[0]).toBe(dialog);
    expect(dialog.getAttribute("aria-label")).toBe("Search sessions");
    for (const control of [
      searchInput(),
      subtasksCheckbox(),
      archivedCheckbox(),
      scopeButton("Project"),
      scopeButton("Workspace"),
      scopeButton("Global"),
      row(1),
    ]) {
      expect(dialog.contains(control)).toBe(true);
    }
  });

  it("closes on a backdrop click and stays open when clicking empty popup areas", () => {
    const { onClose } = mount(makeTasks(100), true);
    for (const selector of [
      ".search-more",
      ".search-footer",
      ".search-results",
    ]) {
      container.querySelector<HTMLElement>(selector)!.click();
      expect(onClose).not.toHaveBeenCalled();
    }

    container.querySelector("dialog")!.click();
    expect(onClose).toHaveBeenCalledOnce();
  });

  it("handles popup shortcuts from focused footer controls", () => {
    const { onClose, onSelect } = mount(new Map(), true, projectContext);
    const project = scopeButton("Project");
    project.focus();
    expect(document.activeElement).toBe(project);
    expect(
      keydown("å", { altKey: true, code: "KeyA" }, project).defaultPrevented,
    ).toBe(true);
    expect(archivedCheckbox().checked).toBe(true);
    expect(document.activeElement).toBe(searchInput());

    const archived = archivedCheckbox();
    archived.focus();
    expect(document.activeElement).toBe(archived);
    expect(keydown("ArrowDown", {}, archived).defaultPrevented).toBe(false);
    expect(keydown("Enter", {}, archived).defaultPrevented).toBe(false);
    expect(onSelect).not.toHaveBeenCalled();
    keydown("Escape", {}, archived);
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it("underlines mnemonics only while Alt is held", () => {
    mount(new Map(), true, projectContext);
    const popup = container.querySelector(".search-popup")!;
    const altHeld = () => popup.classList.contains("alt-held");
    const keyup = (key: string) => {
      void act(() => {
        searchInput().dispatchEvent(
          new KeyboardEvent("keyup", { key, bubbles: true }),
        );
      });
    };

    expect(
      Array.from(
        popup.querySelectorAll(".search-mnemonic"),
        (element) => element.textContent,
      ),
    ).toEqual(["s", "a", "P", "W", "G"]);
    expect(altHeld()).toBe(false);

    keydown("Alt", { altKey: true });
    expect(altHeld()).toBe(true);
    keyup("s");
    expect(altHeld()).toBe(true);
    keyup("Alt");
    expect(altHeld()).toBe(false);

    keydown("Alt", { altKey: true });
    void act(() => {
      window.dispatchEvent(new Event("blur"));
    });
    expect(altHeld()).toBe(false);
  });

  it("shows a draft icon for a pending task with loaded messages", () => {
    const task = scopedTask(42, {
      historyLoaded: true,
      messages: [
        { id: "m1", type: "user", content: [{ type: "text", text: "Draft" }] },
      ],
    });
    mount(taskMap(task), true);

    expect(row(42).querySelector(".task-type-icon.draft")).not.toBeNull();
  });

  it("reports that more sessions are loading for an empty partial list", () => {
    mount(new Map(), false);

    expect(container.querySelector(".search-no-results")?.textContent).toBe(
      "More sessions are loading…",
    );
  });

  it("reports no matches only after the list is complete", () => {
    mount(new Map(), true);

    expect(container.querySelector(".search-no-results")?.textContent).toBe(
      "No matching sessions",
    );
  });

  it("shows known partial results immediately with their normal selection and link", () => {
    const task = {
      ...makeTaskState(17, false, false, "Known partial session"),
      lastActive: 10,
    };
    const { onSelect, onClose } = mount(new Map([[task.uuid, task]]), false);
    const result = container.querySelector<HTMLAnchorElement>(
      ".search-result-item",
    );

    expect(result?.textContent).toContain("Known partial session");
    expect(result?.classList.contains("selected")).toBe(true);
    expect(result?.getAttribute("href")).toBe("/task/17");
    const event = new MouseEvent("click", {
      bubbles: true,
      cancelable: true,
      button: 0,
    });
    result?.dispatchEvent(event);

    expect(event.defaultPrevented).toBe(true);
    expect(onSelect).toHaveBeenCalledWith(17);
    expect(onClose).toHaveBeenCalledOnce();
  });

  it("shows the 99 most recent tasks and counts the remaining matches", () => {
    mount(makeTasks(150), true);

    expect(resultLinks()).toEqual(
      Array.from({ length: 99 }, (_, index) => `/task/${150 - index}`),
    );
    expect(overflow()?.textContent).toBe("…and 51 more");
    expect(overflow()?.hasAttribute("href")).toBe(false);
    expect(overflow()?.classList.contains("search-result-item")).toBe(false);
    expect(overflow()?.tabIndex).toBe(-1);
  });

  it("keeps keyboard and hover selection within the visible results", () => {
    const { onSelect } = mount(makeTasks(150), true);

    void act(() => {
      for (let i = 0; i < 150; i++) {
        searchInput().dispatchEvent(
          new KeyboardEvent("keydown", {
            key: "ArrowDown",
            bubbles: true,
            cancelable: true,
          }),
        );
      }
    });
    expect(selectedLink()).toBe("/task/52");

    void act(() => {
      overflow()!.dispatchEvent(new MouseEvent("mousemove", { bubbles: true }));
    });
    expect(selectedLink()).toBe("/task/52");

    keydown("Enter");
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(52);
  });

  describe("PageUp and PageDown", () => {
    // 20 tasks: row i links to /task/(20 - i).
    const link = (index: number) => `/task/${20 - index}`;
    const stubGeometry = (viewport: number, rowHeight: number) => {
      const list = container.querySelector<HTMLElement>(".search-results")!;
      Object.defineProperty(list, "clientHeight", {
        configurable: true,
        value: viewport,
      });
      for (const item of Array.from(list.children))
        item.getBoundingClientRect = () => ({ height: rowHeight }) as DOMRect;
      return list;
    };

    it("pages down by the visible row count, scrolls with it, clamps and selects", () => {
      const { onSelect } = mount(makeTasks(20), true);
      const list = stubGeometry(280, 35);

      expect(keydown("PageDown").defaultPrevented).toBe(true);
      expect(selectedLink()).toBe(link(8));
      expect(list.scrollTop).toBe(280);
      keydown("PageDown");
      expect(selectedLink()).toBe(link(16));
      expect(list.scrollTop).toBe(560);
      keydown("PageDown");
      expect(selectedLink()).toBe(link(19));
      expect(list.scrollTop).toBe(665);
      keydown("PageDown");
      expect(selectedLink()).toBe(link(19));
      expect(list.scrollTop).toBe(665);
      keydown("Enter");
      expect(onSelect).toHaveBeenCalledExactlyOnceWith(1);
    });

    it("floors a non-exact page ratio", () => {
      mount(makeTasks(20), true);
      const list = stubGeometry(310, 35);
      keydown("PageDown");
      expect(selectedLink()).toBe(link(8));
      expect(list.scrollTop).toBe(280);
    });

    it("pages up, scrolls back clamped at zero and stops at the first result", () => {
      mount(makeTasks(20), true);
      const list = stubGeometry(280, 35);
      keydown("PageDown");
      keydown("PageDown");
      expect(list.scrollTop).toBe(560);
      expect(keydown("PageUp").defaultPrevented).toBe(true);
      expect(selectedLink()).toBe(link(8));
      expect(list.scrollTop).toBe(280);
      list.scrollTop = 100;
      keydown("PageUp");
      expect(selectedLink()).toBe(link(0));
      expect(list.scrollTop).toBe(0);
      keydown("PageUp");
      expect(selectedLink()).toBe(link(0));
      expect(list.scrollTop).toBe(0);
    });

    it.each(["PageDown", "PageUp"])("leaves modified %s alone", (key) => {
      mount(makeTasks(20), true);
      stubGeometry(280, 35);
      for (const modifier of ["ctrlKey", "altKey", "metaKey", "shiftKey"]) {
        expect(keydown(key, { [modifier]: true }).defaultPrevented).toBe(false);
        expect(selectedLink()).toBe(link(0));
      }
    });

    it.each(["PageDown", "PageUp"])(
      "prevents default for %s without results",
      (key) => {
        mount(new Map(), true);
        expect(keydown(key).defaultPrevented).toBe(true);
        expect(container.querySelector(".search-no-results")).not.toBeNull();
        expect(container.querySelector(".selected")).toBeNull();
      },
    );

    it("is not intercepted from focused footer controls", () => {
      mount(makeTasks(20), true);
      const archived = archivedCheckbox();
      archived.focus();
      expect(keydown("PageDown", {}, archived).defaultPrevented).toBe(false);
      expect(keydown("PageUp", {}, archived).defaultPrevented).toBe(false);
    });
  });

  const hover = (type: "mouseenter" | "mousemove", index: number) => {
    void act(() => {
      const row = container.querySelectorAll(".search-result-item")[index]!;
      row.dispatchEvent(new MouseEvent(type));
    });
  };

  it("selects a result when the mouse moves over it", () => {
    const { onSelect } = mount(makeTasks(3), true);

    hover("mousemove", 1);
    expect(selectedLink()).toBe("/task/2");

    keydown("Enter");
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(2);
  });

  it("keeps the first result selected when a row appears under a stationary mouse", () => {
    const { onSelect } = mount(makeTasks(3), true);

    // Browsers send mouseenter, but no mousemove, in this case.
    hover("mouseenter", 1);
    expect(selectedLink()).toBe("/task/3");

    keydown("Enter");
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(3);
  });

  it("hides sub-tasks by default", () => {
    mount(parentAndChild(), true);

    expect(resultLinks()).toEqual(["/task/1"]);
    expect(subtasksCheckbox().checked).toBe(false);
  });

  it("persists sub-task checkbox changes across popup mounts and returns focus to search", () => {
    const tasks = parentAndChild();
    mount(tasks, true);

    void act(() => {
      // jsdom does not move focus when a checkbox or its label is clicked.
      subtasksCheckbox().focus();
      subtasksCheckbox().click();
    });
    expect(resultLinks()).toEqual(["/task/2", "/task/1"]);
    expect(localStorage.getItem("searchIncludeSubtasks")).toBe("true");
    expect(document.activeElement).toBe(searchInput());

    roots.render(null, container);
    mount(tasks, true);
    expect(subtasksCheckbox().checked).toBe(true);
    expect(resultLinks()).toEqual(["/task/2", "/task/1"]);

    void act(() => {
      subtasksCheckbox().focus();
      subtasksCheckbox().labels![0]!.click();
    });
    expect(subtasksCheckbox().checked).toBe(false);
    expect(resultLinks()).toEqual(["/task/1"]);
    expect(localStorage.getItem("searchIncludeSubtasks")).toBe("false");
    expect(document.activeElement).toBe(searchInput());
  });

  it("toggles with Alt+S by physical key and ignores extra modifiers", () => {
    mount(parentAndChild(), true);

    const shortcut = { altKey: true, code: "KeyS" };
    for (const extra of [
      { shiftKey: true },
      { ctrlKey: true },
      { metaKey: true },
    ]) {
      expect(keydown("s", { ...shortcut, ...extra }).defaultPrevented).toBe(
        false,
      );
      expect(subtasksCheckbox().checked).toBe(false);
      expect(resultLinks()).toEqual(["/task/1"]);
    }

    expect(keydown("ß", shortcut).defaultPrevented).toBe(true);
    expect(subtasksCheckbox().checked).toBe(true);
    expect(resultLinks()).toEqual(["/task/2", "/task/1"]);
  });

  it("hides archived tasks until enabled and restores the preference on remount", () => {
    const tasks = taskMap(scopedTask(1), scopedTask(2, { archived: true }));
    mount(tasks, true);

    expect(resultLinks()).toEqual(["/task/1"]);
    expect(archivedCheckbox().checked).toBe(false);

    void act(() => {
      archivedCheckbox().focus();
      archivedCheckbox().labels![0]!.click();
    });
    expect(resultLinks()).toEqual(["/task/2", "/task/1"]);
    expect(localStorage.getItem("searchIncludeArchived")).toBe("true");
    expect(document.activeElement).toBe(searchInput());

    roots.render(null, container);
    mount(tasks, true);
    expect(archivedCheckbox().checked).toBe(true);
    expect(resultLinks()).toEqual(["/task/2", "/task/1"]);
    expect(row(2).querySelector(".task-type-icon-archive")).not.toBeNull();
    expect(row(1).querySelector(".task-type-icon-archive")).toBeNull();
  });

  it("toggles archived results with the physical Alt+A key and ignores extra modifiers", () => {
    mount(taskMap(scopedTask(1, { archived: true })), true);

    const shortcut = { altKey: true, code: "KeyA" };
    for (const extra of [
      { shiftKey: true },
      { ctrlKey: true },
      { metaKey: true },
    ]) {
      expect(keydown("a", { ...shortcut, ...extra }).defaultPrevented).toBe(
        false,
      );
      expect(archivedCheckbox().checked).toBe(false);
      expect(resultLinks()).toEqual([]);
    }

    expect(keydown("å", shortcut).defaultPrevented).toBe(true);
    expect(archivedCheckbox().checked).toBe(true);
    expect(resultLinks()).toEqual(["/task/1"]);
    expect(keydown("å", shortcut).defaultPrevented).toBe(true);
    expect(archivedCheckbox().checked).toBe(false);
    expect(resultLinks()).toEqual([]);
  });

  it("searches globally and consumes scope shortcuts without a scope context", () => {
    localStorage.setItem("searchScope", "project");
    mount(taskMap(...scopedTasks()), true);

    expect(scopeGroup()).toBeNull();
    expect(resultLinks()).toEqual(["/task/4", "/task/3", "/task/2", "/task/1"]);
    expect(keydown("∑", { altKey: true, code: "KeyW" }).defaultPrevented).toBe(
      true,
    );
    expect(localStorage.getItem("searchScope")).toBe("project");
  });

  it("switches between available scopes and remembers the selection on remount", () => {
    const tasks = taskMap(...scopedTasks());
    mount(tasks, true, projectContext);

    expect(scopeGroup()?.getAttribute("role")).toBe("group");
    expect(scopeButton("Global").getAttribute("aria-pressed")).toBe("true");
    expect(scopeButton("Project").getAttribute("aria-pressed")).toBe("false");
    expect(scopeButton("Workspace").getAttribute("aria-pressed")).toBe("false");
    expect(resultLinks()).toEqual(["/task/4", "/task/3", "/task/2", "/task/1"]);

    void act(() => {
      scopeButton("Project").focus();
      scopeButton("Project").click();
    });
    expect(resultLinks()).toEqual(["/task/1"]);
    expect(scopeButton("Project").getAttribute("aria-pressed")).toBe("true");
    expect(document.activeElement).toBe(searchInput());

    void act(() => {
      scopeButton("Global").click();
    });
    keydown("ArrowDown");
    expect(selectedLink()).toBe("/task/3");
    keydown("ArrowDown");
    expect(selectedLink()).toBe("/task/2");

    void act(() => {
      scopeButton("Workspace").click();
    });
    expect(scopeButton("Workspace").getAttribute("aria-pressed")).toBe("true");
    expect(resultLinks()).toEqual(["/task/3", "/task/2", "/task/1"]);
    expect(selectedLink()).toBe("/task/3");
    expect(localStorage.getItem("searchScope")).toBe("workspace");

    roots.render(null, container);
    mount(tasks, true, projectContext);
    expect(scopeButton("Workspace").getAttribute("aria-pressed")).toBe("true");
    expect(resultLinks()).toEqual(["/task/3", "/task/2", "/task/1"]);
  });

  it("uses physical Alt+P, Alt+W and Alt+G to select the scope", () => {
    mount(taskMap(...scopedTasks()), true, projectContext);

    for (const { key, code, label } of [
      { key: "π", code: "KeyP", label: "Project" },
      { key: "∑", code: "KeyW", label: "Workspace" },
      { key: "©", code: "KeyG", label: "Global" },
    ]) {
      expect(keydown(key, { altKey: true, code }).defaultPrevented).toBe(true);
      expect(scopeButton(label).getAttribute("aria-pressed")).toBe("true");
    }
  });

  it("matches shortcuts by the typed letter on a Dvorak layout", () => {
    mount(taskMap(...scopedTasks()), true, projectContext);

    for (const { key, code, label } of [
      { key: "p", code: "KeyR", label: "Project" },
      { key: "w", code: "Comma", label: "Workspace" },
      { key: "g", code: "KeyU", label: "Global" },
    ]) {
      expect(keydown(key, { altKey: true, code }).defaultPrevented).toBe(true);
      expect(scopeButton(label).getAttribute("aria-pressed")).toBe("true");
    }

    keydown("s", { altKey: true, code: "Semicolon" });
    expect(subtasksCheckbox().checked).toBe(true);

    // The physical S key types "o".
    expect(keydown("o", { altKey: true, code: "KeyS" }).defaultPrevented).toBe(
      false,
    );
    expect(subtasksCheckbox().checked).toBe(true);
  });

  it("temporarily uses Workspace when the saved Project scope cannot resolve", () => {
    localStorage.setItem("searchScope", "project");
    mount(taskMap(...scopedTasks()), true, {
      ...projectContext,
      projectPath: null,
    });

    expect(scopeButton("Project").disabled).toBe(true);
    expect(scopeButton("Workspace").getAttribute("aria-pressed")).toBe("true");
    expect(resultLinks()).toEqual(["/task/3", "/task/2", "/task/1"]);
    expect(localStorage.getItem("searchScope")).toBe("project");

    expect(keydown("π", { altKey: true, code: "KeyP" }).defaultPrevented).toBe(
      true,
    );
    expect(scopeButton("Workspace").getAttribute("aria-pressed")).toBe("true");
    expect(resultLinks()).toEqual(["/task/3", "/task/2", "/task/1"]);
    expect(localStorage.getItem("searchScope")).toBe("project");

    void act(() => {
      scopeButton("Global").click();
    });
    expect(keydown("π", { altKey: true, code: "KeyP" }).defaultPrevented).toBe(
      true,
    );
    expect(scopeButton("Global").getAttribute("aria-pressed")).toBe("true");
    expect(localStorage.getItem("searchScope")).toBe("global");
  });

  it("orders and styles attention rows, with a filtered exact ID still pinned first", () => {
    localStorage.setItem("searchScope", "project");
    mount(
      taskMap(
        scopedTask(1, { hasPendingQuestion: true, lastActive: 1 }),
        scopedTask(2, { needsAttention: true, lastActive: 2 }),
        scopedTask(3, { lastActive: 3 }),
        scopedTask(42, {
          archived: true,
          parentTid: 1,
          workspace: "other",
          needsAttention: true,
          lastActive: 4,
        }),
      ),
      true,
      projectContext,
    );

    expect(resultLinks()).toEqual(["/task/1", "/task/2", "/task/3"]);
    expect(row(1).classList.contains("asking")).toBe(true);
    expect(row(1).querySelector(".task-type-icon-question")).not.toBeNull();
    expect(row(2).classList.contains("attention")).toBe(true);
    expect(row(2).querySelector(".task-type-icon-check")).not.toBeNull();
    expect(subtasksCheckbox().checked).toBe(false);
    expect(archivedCheckbox().checked).toBe(false);
    expect(scopeButton("Project").getAttribute("aria-pressed")).toBe("true");

    search("42");
    expect(resultLinks()).toEqual([
      "/task/42",
      "/task/1",
      "/task/2",
      "/task/3",
    ]);
    expect(row(42).querySelector(".task-type-icon-archive")).not.toBeNull();
    expect(row(42).classList.contains("attention")).toBe(true);
  });

  it("finds an excluded sub-task only when its full task ID matches", () => {
    mount(parentAndChild(42), true);

    search("42");
    expect(resultLinks()).toEqual(["/task/42"]);

    search("4");
    expect(resultLinks()).toEqual([]);
  });

  it.each(["project", "workspace"])(
    "pins all exact session ID matches in sort order despite %s, archive and sub-task filters",
    (scope) => {
      localStorage.setItem("searchScope", scope);
      const sessionId = "native-thread-alpha";
      mount(
        taskMap(
          scopedTask(1, { title: `Notes for ${sessionId}`, lastActive: 30 }),
          scopedTask(2, {
            agent_session_id: sessionId,
            archived: true,
            lastActive: 10,
          }),
          scopedTask(3, {
            agent_session_id: sessionId,
            parentTid: 1,
            lastActive: 20,
          }),
          scopedTask(4, {
            agent_session_id: sessionId,
            workspace: "other",
            lastActive: 15,
          }),
        ),
        true,
        projectContext,
      );

      expect(resultLinks()).toEqual(["/task/1"]);
      search(`  ${sessionId}  `);
      expect(resultLinks()).toEqual([
        "/task/3",
        "/task/4",
        "/task/2",
        "/task/1",
      ]);
    },
  );

  it("finds a task by its full session ID and ignores a partial ID", () => {
    const sessionId = "native-thread-alpha";
    mount(taskMap(scopedTask(1, { agent_session_id: sessionId })), true);

    search(sessionId);
    expect(resultLinks()).toEqual(["/task/1"]);

    search("native-thread");
    expect(resultLinks()).toEqual([]);
  });

  it("pins the exact task ID ahead of newer partial matches when results are capped", () => {
    const tasks = makeTasks(151, {
      tid: (index) => (index === 0 ? 5 : index * 10 + 5),
      parentTid: (index) => (index === 0 ? 15 : undefined),
    });
    const { onSelect } = mount(tasks, true);

    search("5");
    expect(resultLinks()).toHaveLength(99);
    expect(resultLinks()[0]).toBe("/task/5");
    expect(overflow()?.textContent).toBe("…and 52 more");

    keydown("Enter");
    expect(onSelect).toHaveBeenCalledExactlyOnceWith(5);
  });

  it.each([
    {
      change: "typing a query",
      update: (input: HTMLInputElement) => {
        input.value = "5";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      },
      firstTid: 5,
      links: [5, 25, 15],
    },
    {
      change: "toggling sub-tasks with Alt+S",
      update: (input: HTMLInputElement) => {
        input.dispatchEvent(
          new KeyboardEvent("keydown", {
            code: "KeyS",
            altKey: true,
            bubbles: true,
          }),
        );
      },
      firstTid: 25,
      links: [25, 15, 5],
    },
  ])(
    "selects the first result immediately after $change",
    ({ update, firstTid, links }) => {
      const { onSelect } = mount(
        makeTasks(3, {
          tid: (index) => 5 + index * 10,
          parentTid: (index) => (index === 0 ? 15 : undefined),
        }),
        true,
      );
      keydown("ArrowDown");
      expect(selectedLink()).toBe("/task/15");

      void act(() => {
        // Commit the updated results before act flushes passive effects.
        // eslint-disable-next-line @typescript-eslint/unbound-method
        const schedule = options.debounceRendering;
        let drain!: () => void;
        options.debounceRendering = (flush) => {
          drain = flush;
        };
        try {
          const input = searchInput();
          update(input);
          drain();
          expect(resultLinks()).toEqual(links.map((tid) => `/task/${tid}`));
          input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter" }));
          expect(onSelect).toHaveBeenCalledExactlyOnceWith(firstTid);
        } finally {
          options.debounceRendering = schedule;
        }
      });
    },
  );

  it("marks only the drafted search result", () => {
    mount(
      taskMap(
        scopedTask(1, { status: "completed" }),
        scopedTask(2, { status: "completed" }),
      ),
      true,
      null,
      new Set([2]),
    );

    expect(row(2).querySelector(".task-type-icon-draft-pencil")).not.toBeNull();
    expect(row(1).querySelector(".task-type-icon-draft-pencil")).toBeNull();
  });

  it("uses the search result's project catalog for its icon", () => {
    mount(
      taskMap(
        scopedTask(1, { taskType: "flaky_investigator", projectPath: "/proj" }),
        scopedTask(2, {
          taskType: "flaky_investigator",
          projectPath: "/other",
        }),
      ),
      true,
    );

    expect(row(1).querySelector(".task-type-icon-bug")).not.toBeNull();
    expect(row(2).querySelector(".task-type-icon-dot")).not.toBeNull();
  });

  it("names the task type on a search result", () => {
    mount(taskMap(scopedTask(1, { taskType: "plan" })), true);

    expect(
      row(1).querySelector(".task-type-icon-plan-mode")?.getAttribute("title"),
    ).toBe("plan");
  });

  it("focuses the input during the render commit", () => {
    const previous = container.appendChild(document.createElement("textarea"));
    previous.focus();
    expect(document.activeElement).toBe(previous);
    const popupRoot = roots.create();

    void act(() => {
      render(
        withTaskLinks(
          <OverlayProvider>
            <SearchPopup
              readInputDraft={() => ""}
              tasksLoaded
              scopeContext={null}
              onSelect={vi.fn()}
              onClose={vi.fn()}
              getTaskHref={(tid) => `/task/${tid}`}
            />
          </OverlayProvider>,
        ),
        popupRoot,
      );

      expect(document.activeElement).toBe(
        popupRoot.querySelector(".search-input"),
      );
    });
  });

  it("finds an untitled pending draft by its first 100 characters of prompt", () => {
    const draft = "x".repeat(100) + " tail-beyond-label";
    const task = {
      ...makeTaskState(7, false, false, ""),
      uuid: "task-7",
      serverDraft: `  fix   the\nflaky ${draft}`,
    };
    mount(new Map([[task.uuid, task]]), true);

    search("the flaky xx");
    expect(resultLinks()).toEqual(["/task/7"]);
    expect(row(7).querySelector(".search-result-title")!.textContent).toBe(
      ("fix the flaky " + draft).slice(0, 100),
    );

    search("tail-beyond-label");
    expect(resultLinks()).toEqual([]);
  });

  it("counts matches in a list of 50,000 tasks as the query crosses the cap", () => {
    const tasks = makeTasks(50_000, {
      parentTid: (index) =>
        index % 5 === 0 ? undefined : index - (index % 5) + 1,
      title: (index) => {
        if (index < 5 * 99) return "Review search";
        if (index < 5 * 100) return "Review storage";
        return "Build";
      },
    });
    mount(tasks, true);

    expect(resultLinks()).toHaveLength(99);
    expect(overflow()?.textContent).toBe("…and 9901 more");

    search("review");
    expect(resultLinks()).toHaveLength(99);
    expect(overflow()?.textContent).toBe("…and 1 more");

    search("review search");
    expect(resultLinks()).toHaveLength(99);
    expect(overflow()).toBeNull();
  });
});
