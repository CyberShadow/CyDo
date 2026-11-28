// @vitest-environment jsdom

import { OverlayProvider } from "../overlay";
import type { ComponentProps } from "preact";
import { act } from "preact/test-utils";
import { mockMultiRangeSelection } from "../test-support/multiRangeSelection";
import { ownedRoots } from "../test-support/preactAct";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { withTaskLinks } from "../test-support/taskLinks";
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from "vitest";
import renderToString from "preact-render-to-string";
import { reduceMessage } from "../sessionReducer";
import { resetTaskForHistoryReplay } from "../historyReplayReset";
import { makeTaskState, type TaskState } from "../types";
import { createOrdinaryDraftStore } from "../ordinaryDraftStore";

vi.hoisted(() => {
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      observe() {}
      disconnect() {}
    },
  );
  vi.stubGlobal("CSS", { supports: () => false });
  vi.stubGlobal("matchMedia", () => ({
    matches: true,
    addEventListener() {},
    removeEventListener() {},
  }));
});

import { SessionView } from "./SessionView";

const roots = ownedRoots();

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

function session(
  state: Partial<TaskState> = {},
  exportMode = false,
  addToast?: ComponentProps<typeof SessionView>["addToast"],
  onBackgroundToolCall?: ComponentProps<
    typeof SessionView
  >["onBackgroundToolCall"],
  createdByTid?: number,
) {
  return withTaskLinks(
    <OverlayProvider>
      <SessionView
        heicConversion={{ available: false }}
        getHeicConversion={() => ({ available: false })}
        task={{ ...makeTaskState(7), ...state }}
        createdByTid={createdByTid}
        connectionStatus="connected"
        tasksLoading={false}
        isActive={true}
        exportMode={exportMode}
        addToast={addToast}
        onBackgroundToolCall={onBackgroundToolCall}
        onSend={() => {}}
        onInterrupt={() => {}}
        onStop={() => {}}
        onCloseStdin={() => {}}
        onResume={() => {}}
        onFork={() => {}}
        onUndo={() => {}}
        onUndoConfirm={() => {}}
        onUndoDismiss={() => {}}
        onEditMessage={() => {}}
        onEditRawEvent={() => {}}
        onClearInputDraft={() => {}}
        ordinaryDraftStore={createOrdinaryDraftStore()}
        onAskUserResponse={() => {}}
        onPermissionPromptResponse={() => {}}
        onPermissionPromptCancelTimeout={() => {}}
        theme="dark"
        onToggleTheme={() => {}}
        onToggleSidebar={() => {}}
      />
    </OverlayProvider>,
  );
}

it.each([
  { alive: true, capability: {}, count: 0 },
  {
    alive: false,
    capability: { supports_tool_call_backgrounding: true },
    count: 0,
  },
  {
    alive: true,
    capability: { supports_tool_call_backgrounding: true },
    count: 1,
  },
])(
  "shows $count Background controls with alive=$alive and capability=$capability",
  ({ alive, capability, count }) => {
    let task = reduceMessage(
      { ...makeTaskState(7), alive, historyLoaded: true },
      {
        type: "session/init",
        session_id: "sid",
        model: "claude-sonnet",
        cwd: "/w",
        tools: [],
        agent_version: "1.0.0",
        permission_mode: "default",
        agent: "claude",
        supports_file_revert: false,
        ...capability,
      },
    );
    task = reduceMessage(task, {
      type: "item/started",
      item_id: "bash-call",
      item_type: "tool_use",
      name: "Bash",
      input: { command: "echo hello" },
    });
    task = reduceMessage(task, {
      type: "task/started",
      task_id: "bash-task",
      tool_use_id: "bash-call",
      is_backgrounded: false,
    });

    const root = document.createElement("div");
    root.innerHTML = renderToString(session(task, false, undefined, vi.fn()));

    expect(root.querySelectorAll(".btn-background")).toHaveLength(count);
  },
);

it("omits the creator label and chip when a session has no creator", () => {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    session({
      historyLoaded: true,
      messages: [{ id: "prompt", type: "user", content: [] }],
    }),
  );

  const messages = root.querySelector(".message-list")!;
  expect(messages.textContent).not.toContain("Created by");
  expect(
    messages.querySelector('[data-testid="banner-created-by"]'),
  ).toBeNull();
});

it("keeps raw inspection but hides history mutations on import offers", () => {
  const state: Partial<TaskState> = {
    historyLoaded: true,
    messages: [
      { id: "prompt", type: "user", content: [], seq: 1, rawSource: {} },
    ],
    replacementEvents: new Map([
      [
        1,
        {
          type: "item/started",
          item_id: "prompt",
          item_type: "user_message",
          history_boundary: { anchor: "before:turn", kind: "user" },
        },
      ],
    ]),
    historyOperations: {
      fork: { first_user: "jsonl" },
      undo: { first_user: "jsonl" },
      edit_message: true,
      edit_raw_event: true,
    },
  };
  const imported = renderToString(session({ ...state, status: "completed" }));
  const offer = renderToString(session({ ...state, status: "importable" }));

  for (const action of ["fork-btn", "undo-btn", "Edit message"]) {
    expect(imported).toContain(action);
    expect(offer).not.toContain(action);
  }
  expect(offer).toContain("View source");
});

it.each([
  ["an exported session", true, "/w/report.md", "/w/app.d"],
  ["a session with an empty cwd", false, "report.md", "app.d"],
] as const)(
  "renders assistant local embeds inert in %s",
  async (_name, exported, report, source) => {
    const previousObserver = globalThis.IntersectionObserver;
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
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockImplementation(() => new Promise(() => {}));
    const root = roots.create();

    try {
      await act(() => {
        roots.render(
          session(
            {
              historyLoaded: true,
              status: "completed",
              sessionInfo: {
                sessionId: "sid",
                model: "claude-sonnet",
                version: "1.0.0",
                cwd: exported ? "/w" : "",
                tools: [],
                permission_mode: "default",
                supports_file_revert: false,
              },
              messages: [
                {
                  id: "reply",
                  type: "assistant",
                  content: [],
                  blockIds: ["text"],
                },
              ],
              blocks: new Map([
                [
                  "text",
                  {
                    itemId: "text",
                    type: "text",
                    text: `![Local report](${report}) [Source](${source})`,
                    completed: true,
                    creationOrder: 0,
                  },
                ],
              ]),
            },
            exported,
          ),
          root,
        );
      });

      const markdown = root.querySelector(".assistant-message .markdown")!;
      expect(
        Array.from(
          markdown.querySelectorAll("span.local-file-link-inert"),
          (span) => span.textContent,
        ),
      ).toEqual(["Local report", "Source"]);
      expect(markdown.querySelector("a, img, button, figure")).toBeNull();
      expect(fetchMock).not.toHaveBeenCalled();
    } finally {
      fetchMock.mockRestore();
      vi.stubGlobal("IntersectionObserver", previousObserver);
    }
  },
);

describe("SessionView linked files", () => {
  const report = "/w/report.md";
  const notes = "/w/notes.md";

  function linkedSession() {
    const task = makeTaskState(7, false, false, undefined, true);
    task.status = "completed";
    task.messages = [
      { id: "reply", type: "assistant", content: [], blockIds: ["text"] },
    ];
    task.blocks.set("text", {
      itemId: "text",
      type: "text",
      text: `[Report](${report}) [Notes](${notes})`,
      completed: true,
      creationOrder: 0,
    });
    return task;
  }

  async function click(root: HTMLElement, selector: string) {
    await act(() => {
      const button = root.querySelector<HTMLButtonElement>(selector);
      expect(button).not.toBeNull();
      button!.click();
    });
  }

  function openLink(root: HTMLElement, path: string) {
    return click(root, `button[aria-label="Open ${path} in the file viewer"]`);
  }

  function selectedPath(root: HTMLElement) {
    return root
      .querySelector(".file-tree-item.selected")
      ?.getAttribute("title");
  }

  it("opens a link in Live and keeps its tree entry when reopened via another link", async () => {
    const root = roots.create();
    const task = linkedSession();
    roots.render(session(task), root);
    await openLink(root, report);
    expect(selectedPath(root)).toBe(report);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");

    await click(root, ".file-viewer-close");
    expect(root.querySelector(".file-viewer")).toBeNull();

    await openLink(root, notes);
    expect(selectedPath(root)).toBe(notes);
    expect(
      root.querySelectorAll(`.file-tree-item[title="${report}"]`),
    ).toHaveLength(1);
  });

  it("opens a relative Markdown link in the same entry as a tracked edit", async () => {
    const root = roots.create();
    let task = reduceMessage(linkedSession(), {
      type: "session/init",
      model: "claude-sonnet",
      agent_version: "1.0.0",
      session_id: "sid",
      cwd: "/w",
      tools: [],
      permission_mode: "default",
      agent: "claude",
      supports_file_revert: false,
    });
    task = reduceMessage(task, {
      type: "item/started",
      item_type: "tool_use",
      item_id: "write-report",
      name: "Write",
      input: { file_path: "./docs/report.md", content: "# Report" },
    });
    task = reduceMessage(task, {
      type: "item/result",
      item_id: "write-report",
      content: [],
    });
    task = reduceMessage(task, {
      type: "item/started",
      item_type: "text",
      item_id: "link-report",
      text: "[Report](docs/report.md)",
    });
    roots.render(session(task), root);

    const path = "/w/docs/report.md";
    await click(root, 'button[title="View file"]');
    expect(selectedPath(root)).toBe(path);
    await openLink(root, path);
    expect(selectedPath(root)).toBe(path);
    expect(root.querySelectorAll(".file-tree-item")).toHaveLength(1);
    expect(
      Array.from(
        root.querySelectorAll(".content-viewer-tabs button"),
        (tab) => tab.textContent,
      ),
    ).toEqual(["Source", "Diff", "Cumulative", "Rendered", "Live"]);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");
  });

  it("keeps edit-derived views available without Live in an exported session", async () => {
    const root = roots.create();
    const initial = { ...linkedSession(), driver: "claude" as const };
    let task = reduceMessage(initial, {
      type: "item/started",
      item_type: "tool_use",
      item_id: "write-export",
      name: "Write",
      input: { file_path: report, content: "# Exported edit" },
    });
    task = reduceMessage(task, {
      type: "item/result",
      item_id: "write-export",
      content: [],
    });

    const fetchMock = vi.spyOn(globalThis, "fetch");
    try {
      roots.render(session(task, true), root);
      await click(root, 'button[title="View file"]');
      expect(selectedPath(root)).toBe(report);
      expect(
        Array.from(
          root.querySelectorAll(".content-viewer-tabs button"),
          (tab) => tab.textContent,
        ),
      ).toEqual(["Source", "Diff", "Cumulative", "Rendered"]);
      expect(root.querySelector(".edit-history")).not.toBeNull();
      expect(fetchMock).not.toHaveBeenCalled();
    } finally {
      fetchMock.mockRestore();
    }
  });

  it("keeps a linked selection open when replay clears its tracked entry", async () => {
    const root = roots.create();
    const task = linkedSession();
    task.trackedFiles.set(report, {
      path: report,
      edits: [
        {
          toolUseId: "write",
          messageId: "reply",
          filePath: report,
          type: "write",
          op: "add",
          status: "applied",
          source: "claude-tool",
          payload: { mode: "full_content", content: "# Original edit" },
        },
      ],
    });
    roots.render(session(task), root);
    await openLink(root, report);
    expect(selectedPath(root)).toBe(report);

    roots.render(session(resetTaskForHistoryReplay(task, 1)), root);
    expect(selectedPath(root)).toBe(report);
    expect(
      root.querySelector(".content-viewer-tabs .active")?.textContent,
    ).toBe("Live");
  });
});

describe("tracked files", () => {
  it("opens and closes the tracked-files viewer from the task bar", async () => {
    const root = roots.create();
    const paths = [
      "/project/z.txt",
      "/project/dir/b.txt",
      "/project/dir/a.txt",
    ];
    const trackedFiles: TaskState["trackedFiles"] = new Map(
      paths.map((path) => [
        path,
        {
          path,
          edits: [
            {
              toolUseId: path,
              messageId: "write",
              filePath: path,
              type: "write",
              status: "applied",
              payload: { mode: "full_content", content: "tracked text" },
            },
          ],
        },
      ]),
    );
    roots.render(session({ trackedFiles }), root);

    const files = root.querySelector<HTMLButtonElement>(
      '[aria-label="Files 3"]',
    )!;
    expect(root.querySelector(".file-viewer")).toBeNull();
    await act(() => {
      files.click();
    });
    expect(files.getAttribute("aria-pressed")).toBe("true");
    expect(
      root.querySelector(".file-tree-item.selected")?.getAttribute("title"),
    ).toBe("/project/dir/a.txt");
    expect(
      root.querySelector(".content-viewer-tabs button.active")?.textContent,
    ).toBe("Cumulative");
    const file = trackedFiles.get("/project/dir/a.txt")!;
    const updatedFiles = new Map(trackedFiles);
    updatedFiles.set(file.path, {
      ...file,
      edits: [
        ...file.edits,
        {
          ...file.edits[0]!,
          toolUseId: "later-write",
          payload: { mode: "full_content", content: "newly tracked text" },
        },
      ],
    });
    expect(root.querySelector(".content-viewer-body")?.textContent).toContain(
      "tracked text",
    );
    roots.render(session({ trackedFiles: updatedFiles }), root);
    expect(root.querySelector(".content-viewer-body")?.textContent).toContain(
      "newly tracked text",
    );

    await act(() => {
      files.click();
    });
    expect(files.getAttribute("aria-pressed")).toBe("false");
    expect(root.querySelector(".file-viewer")).toBeNull();
  });
});

it.each([
  {
    prompt: {
      pendingAskUser: {
        toolUseId: "ask",
        questions: [{ question: "Choose", header: "Choice", options: [] }],
      },
    },
    toast: 'Open an "Other" answer to quote into it',
  },
  {
    prompt: {
      pendingPermission: {
        toolUseId: "permission",
        toolName: "Bash",
        input: { command: "ls" },
      },
    },
    toast: "Click Deny to add a reason, then quote into it",
  },
])(
  "preserves the selection and shows '$toast' on quote shortcut",
  async ({ prompt, toast }) => {
    const root = roots.create();
    const addToast = vi.fn();
    const selectedText = "Text to quote";
    roots.render(
      session(
        {
          ...prompt,
          historyLoaded: true,
          messages: [
            {
              id: "prompt",
              type: "user",
              content: [{ type: "text", text: selectedText }],
            },
          ],
        },
        false,
        addToast,
      ),
      root,
    );

    const range = document.createRange();
    range.selectNodeContents(
      root.querySelector(".message-list .user-message")!,
    );
    const selection = window.getSelection()!;
    try {
      await act(() => {
        selection.removeAllRanges();
        selection.addRange(range);
      });
      expect(selection.toString()).toContain(selectedText);
      const before = selection.toString();
      const shortcut = new KeyboardEvent("keydown", {
        key: "r",
        bubbles: true,
        cancelable: true,
      });
      await act(() => {
        document.dispatchEvent(shortcut);
      });
      expect(addToast).toHaveBeenCalledExactlyOnceWith("info", toast);
      expect(selection.toString()).toBe(before);
      expect(shortcut.defaultPrevented).toBe(true);
    } finally {
      selection.removeAllRanges();
    }
  },
);

describe("SessionView Markdown copy shortcut", () => {
  const selection = window.getSelection()!;
  const markdown = "**Selected text**";
  const clipboard = { setData: vi.fn() };
  function dispatchCopy() {
    const event = new Event("copy", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: clipboard });
    return document.dispatchEvent(event);
  }

  const execCommand = vi.fn((command: string) => {
    expect(command).toBe("copy");
    expect(dispatchCopy()).toBe(false);
    return true;
  });

  beforeEach(() => {
    clipboard.setData.mockClear();
    execCommand.mockClear();
    Object.defineProperty(document, "execCommand", {
      configurable: true,
      value: execCommand,
    });
  });

  afterEach(() => {
    selection.removeAllRanges();
    Reflect.deleteProperty(document, "execCommand");
  });

  function renderMessage(messageMarkdown = markdown) {
    const root = roots.create();
    const addToast = vi.fn();
    roots.render(
      session(
        {
          historyLoaded: true,
          messages: [
            { id: "reply", type: "assistant", content: [], blockIds: ["text"] },
          ],
          blocks: new Map([
            [
              "text",
              {
                itemId: "text",
                type: "text",
                text: messageMarkdown,
                completed: true,
                creationOrder: 0,
              },
            ],
          ]),
        },
        false,
        addToast,
      ),
      root,
    );

    const text = root.querySelector(".message-list strong")!.firstChild as Text;
    selection.setBaseAndExtent(text, 0, text, text.length);
    return { root, text, addToast };
  }

  function press(target: EventTarget, options: KeyboardEventInit = {}) {
    const event = new KeyboardEvent("keydown", {
      key: "c",
      bubbles: true,
      cancelable: true,
      ...options,
    });
    target.dispatchEvent(event);
    return event;
  }

  function selectCollapsedRanges(text: Text) {
    const multi = mockMultiRangeSelection();
    multi.selection.removeAllRanges();
    for (const offset of [0, text.length]) {
      const range = document.createRange();
      range.setStart(text, offset);
      range.collapse(true);
      multi.selection.addRange(range);
    }
    expect(multi.selection.isCollapsed).toBe(false);
    return multi;
  }

  it("copies the Markdown as plain text and leaves the message selected", () => {
    const { text, addToast } = renderMessage();

    expect(press(document).defaultPrevented).toBe(true);
    expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
      "text/plain",
      markdown,
    );
    expect(addToast).toHaveBeenCalledExactlyOnceWith(
      "info",
      "Copied as Markdown",
    );
    expect(selection.anchorNode).toBe(text);
    expect(selection.anchorOffset).toBe(0);
    expect(selection.focusNode).toBe(text);
    expect(selection.focusOffset).toBe(text.length);
  });

  it.each([
    ["Control", { ctrlKey: true }],
    ["Meta", { metaKey: true }],
    ["Alt", { altKey: true }],
    ["Shift", { shiftKey: true }],
  ] as const)("leaves %s-modified copy alone", (_modifier, options) => {
    const { addToast } = renderMessage();

    expect(press(document, options).defaultPrevented).toBe(false);
    expect(execCommand).not.toHaveBeenCalled();
    expect(addToast).not.toHaveBeenCalled();
  });

  it("leaves typing in the composer alone while a message is selected", () => {
    const { root, addToast } = renderMessage();

    expect(press(root.querySelector("textarea")!).defaultPrevented).toBe(false);
    expect(execCommand).not.toHaveBeenCalled();
    expect(addToast).not.toHaveBeenCalled();
  });

  it.each(["collapsed", "outside"] as const)(
    "focuses the composer for c with a selection that is %s",
    (kind) => {
      const { root, text, addToast } = renderMessage();
      if (kind === "collapsed") {
        selection.collapse(text, 0);
      } else {
        const outside = roots.create();
        outside.textContent = "Outside the session";
        selection.selectAllChildren(outside);
      }

      expect(press(document).defaultPrevented).toBe(false);
      expect(execCommand).not.toHaveBeenCalled();
      expect(addToast).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(root.querySelector("textarea"));
    },
  );

  it.each([false, true])(
    "focuses the composer when execCommand returns %s without a copy event",
    (commandResult) => {
      const { root, addToast } = renderMessage();
      execCommand.mockReturnValueOnce(commandResult);

      expect(press(document).defaultPrevented).toBe(false);
      expect(execCommand).toHaveBeenCalledExactlyOnceWith("copy");
      expect(addToast).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(root.querySelector("textarea"));

      expect(dispatchCopy()).toBe(true);
      expect(clipboard.setData).not.toHaveBeenCalled();
    },
  );

  it("focuses the composer for c when every message range is collapsed", () => {
    const { root, text, addToast } = renderMessage();
    const multi = selectCollapsedRanges(text);
    try {
      expect(press(document).defaultPrevented).toBe(false);
      expect(document.activeElement).toBe(root.querySelector("textarea"));
      expect(execCommand).not.toHaveBeenCalled();
      expect(addToast).not.toHaveBeenCalled();
    } finally {
      multi.restore();
    }
  });

  it("does not quote or clear collapsed message ranges on r", () => {
    const { root, text } = renderMessage();
    const multi = selectCollapsedRanges(text);
    try {
      expect(press(document, { key: "r" }).defaultPrevented).toBe(false);
      expect(root.querySelector("textarea")!.value).toBe("");
      expect(multi.selection.rangeCount).toBe(2);
    } finally {
      multi.restore();
    }
  });

  it("focuses the composer when the copy listener writes but execCommand returns false", () => {
    const { root, addToast } = renderMessage();
    execCommand.mockImplementationOnce(() => {
      expect(dispatchCopy()).toBe(false);
      return false;
    });

    expect(press(document).defaultPrevented).toBe(false);
    expect(document.activeElement).toBe(root.querySelector("textarea"));
    expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
      "text/plain",
      markdown,
    );
    expect(addToast).not.toHaveBeenCalled();
  });

  it("copies all selected ranges as Markdown in document order", () => {
    const laterMarkdown = "*Later text*";
    const { root } = renderMessage(
      `${markdown}\n\nUnselected\n\n${laterMarkdown}`,
    );
    const [first, , last] = root.querySelectorAll(".message-list p");
    const earlier = document.createRange();
    earlier.selectNodeContents(first!);
    const later = document.createRange();
    later.selectNodeContents(last!);

    const multi = mockMultiRangeSelection();
    try {
      multi.selection.removeAllRanges();
      multi.selection.addRange(later);
      multi.selection.addRange(earlier);

      expect(press(document).defaultPrevented).toBe(true);
      expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
        "text/plain",
        `${markdown}\n\n${laterMarkdown}`,
      );
    } finally {
      multi.restore();
    }
  });

  it("keeps the mobile Quote button after copying and hides it after quoting", async () => {
    const previousMatchMedia = window.matchMedia;
    vi.stubGlobal("matchMedia", (query: string) => ({
      addEventListener() {},
      removeEventListener() {},
      matches: query === "(pointer: coarse)",
    }));
    Object.defineProperty(Range.prototype, "getBoundingClientRect", {
      configurable: true,
      value: () => new DOMRect(10, 20, 30, 40),
    });
    const selectionChanged = () => {
      document.dispatchEvent(new Event("selectionchange"));
    };

    try {
      const { root, text } = renderMessage();
      const quoteButton = () =>
        root.querySelector<HTMLButtonElement>(".quote-selection-btn");

      await act(selectionChanged);
      expect(quoteButton()?.textContent).toBe("Quote");

      await act(() => {
        press(document);
        selectionChanged();
      });
      expect(clipboard.setData).toHaveBeenCalledExactlyOnceWith(
        "text/plain",
        markdown,
      );
      expect(quoteButton()?.textContent).toBe("Quote");

      await act(() => {
        quoteButton()!.click();
        selectionChanged();
      });
      expect(quoteButton()).toBeNull();
      expect(selection.rangeCount).toBe(0);
      expect(root.querySelector("textarea")!.value).toBe(`> ${markdown}\n\n`);

      const multi = selectCollapsedRanges(text);
      try {
        await act(selectionChanged);
        expect(quoteButton()).toBeNull();
      } finally {
        multi.restore();
      }
    } finally {
      Reflect.deleteProperty(Range.prototype, "getBoundingClientRect");
      vi.stubGlobal("matchMedia", previousMatchMedia);
    }
  });
});

describe("existing task details", () => {
  it.each([undefined, 12])(
    "shows the creator only in the task details panel when supplied (%j)",
    async (createdByTid) => {
      const root = roots.create();
      roots.render(
        session(
          {
            historyLoaded: true,
            messages: [{ id: "prompt", type: "user", content: [] }],
          },
          false,
          undefined,
          undefined,
          createdByTid,
        ),
        root,
      );
      expect(root.querySelector('a[href="/task/12"]')).toBeNull();

      const toggle = root.querySelector<HTMLButtonElement>(
        'button[aria-label="Task details"]',
      )!;
      await act(() => {
        toggle.click();
      });
      const panel = root.querySelector('section[aria-label="Task details"]')!;
      expect(panel).not.toBeNull();
      expect(root.querySelector(".message-list")?.textContent).not.toContain(
        "Created by",
      );
      expect(panel.querySelector('[aria-label="Task settings"]')).toBeNull();
      if (createdByTid !== undefined) {
        expect(
          panel.querySelector('a[href="/task/12"]')?.textContent,
        ).toContain("Task #12");
      } else {
        expect(panel.textContent).not.toContain("Created by");
      }
    },
  );

  it("marks the toggle for an override but clears it when only a title remains", () => {
    const root = roots.create();
    const state = { title: "An existing title" };
    const modified = () =>
      root
        .querySelector('button[aria-label="Task details"]')!
        .hasAttribute("data-modified");

    roots.render(session(state), root);
    expect(modified()).toBe(false);
    roots.render(session({ ...state, overrides: { read_only: false } }), root);
    expect(modified()).toBe(true);
    roots.render(session({ ...state, overrides: {} }), root);
    expect(modified()).toBe(false);
  });
});
