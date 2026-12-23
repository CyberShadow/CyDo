/** @vitest-environment jsdom */

import { taskBarFixture } from "../testFixtures/taskBar";
import type { TaskBarInputs } from "../taskBarSlots";
import { withTaskLinks } from "../test-support/taskLinks";

import { Modal, OverlayProvider } from "../overlay";
import { h, options, type VNode } from "preact";
import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { describe, expect, it, onTestFinished, vi } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { reduceMessage } from "../sessionReducer";
import { makeTaskState } from "../types";
import styles from "../styles.css?inline";
import {
  isCompactingStatus,
  normalizeSessionStatus,
  SystemBanner,
} from "./SystemBanner";
describe("SystemBanner status helpers", () => {
  it("recognizes codex compacting status strings", () => {
    expect(isCompactingStatus("compacting")).toBe(true);
    expect(isCompactingStatus("Compacting context...")).toBe(true);
  });

  it("does not treat non-compacting statuses as compacting", () => {
    expect(isCompactingStatus("future-status")).toBe(false);
    expect(isCompactingStatus("compacted")).toBe(false);
  });

  it("normalizes empty status strings to null", () => {
    expect(normalizeSessionStatus("")).toBeNull();
    expect(normalizeSessionStatus("   ")).toBeNull();
    expect(normalizeSessionStatus("compacting")).toBe("compacting");
  });
});

describe("task bar", () => {
  const roots = ownedRoots();
  const defaults = {
    connectionStatus: "connected",
    tasksLoading: false,
    theme: "dark",
    onToggleTheme: () => {},
  } as const;
  type BarProps = Partial<Parameters<typeof SystemBanner>[0]> &
    Partial<TaskBarInputs>;
  function Bar({
    alive,
    paused,
    canKill,
    endRequested,
    archived,
    archiving,
    pauseRefusal,
    stopRefusal,
    resumeRefusal,
    archiveRefusal,
    ...props
  }: BarProps) {
    const [open, onOpenChange] = useState(false);
    return h(SystemBanner, {
      ...defaults,
      bar: {
        pane: "task",
        inputs: taskBarFixture({
          alive: alive ?? false,
          paused: paused ?? false,
          canKill: canKill ?? false,
          endRequested: endRequested ?? false,
          archived: archived ?? false,
          archiving: archiving ?? false,
          pauseRefusal,
          stopRefusal,
          resumeRefusal,
          archiveRefusal,
        }),
      },
      panel: props.tid === undefined ? undefined : { open, onOpenChange },
      ...props,
    });
  }
  const bar = (props: BarProps = {}, asking = false) => {
    const task = { ...makeTaskState(1), hasPendingQuestion: asking };
    return withTaskLinks(h(OverlayProvider, { children: h(Bar, props) }), {
      tasks: new Map([[task.uuid, task]]),
    });
  };

  it("indicates on the sidebar toggle that a session needs an answer", () => {
    const root = roots.create();
    roots.render(bar({ onToggleSidebar: vi.fn() }, true), root);

    const toggle = root.querySelector(".hamburger-btn.has-question")!;
    expect(toggle.getAttribute("title")).toBe(
      "Toggle sidebar — sessions need an answer",
    );
    expect(
      toggle.querySelector(".task-type-icon.task-type-icon-question.asking"),
    ).not.toBeNull();
    expect(
      getComputedStyle(toggle.querySelector(".task-type-icon-question.asking")!)
        .maskImage,
    ).toContain("data:image/svg+xml");
  });

  it("re-renders only the wait slot as the elapsed time ticks", () => {
    vi.useFakeTimers();
    const rendered: string[] = [];
    const hooks = options as { diffed?: (vnode: VNode) => void };
    const diffed = hooks.diffed;
    onTestFinished(() => {
      hooks.diffed = diffed;
      vi.useRealTimers();
    });
    const root = roots.create();
    roots.render(
      bar({
        connectionStatus: "disconnected",
        connectionWait: { stage: "unreachable", since: 0 },
        onToggleSidebar: vi.fn(),
      }),
      root,
    );
    hooks.diffed = (vnode) => {
      if (typeof vnode.type === "function") rendered.push(vnode.type.name);
      diffed?.(vnode);
    };

    void act(() => {
      vi.advanceTimersByTime(4000);
    });

    expect(root.querySelector(".task-bar-title")?.textContent).toBe(
      "Server not reachable, retrying… 4s",
    );
    expect(new Set(rendered)).toEqual(new Set(["ConnectionWaitTitle"]));
  });

  it.each([
    ["connecting", true, "connecting", "Connecting…", "Connecting…"],
    ["disconnected", true, "disconnected", "Disconnected", "Review task"],
    ["connected", true, "loading", "Loading…", "Review task"],
    ["connected", false, "connected", "Claude Code", "Review task"],
  ] as const)(
    "exposes connection state %s/%s in the task bar",
    (connectionStatus, tasksLoading, connection, tooltip, title) => {
      const root = roots.create();
      roots.render(
        bar({
          connectionStatus,
          tasksLoading,
          tid: 42,
          title: "Review task",
          agentName: "claude",
          agentDisplayName: "Claude Code",
        }),
        root,
      );

      const taskBar = root.querySelector(".task-bar")!;
      expect(taskBar.getAttribute("data-connection")).toBe(connection);
      expect(taskBar.querySelector(".task-bar-title")?.textContent).toBe(title);
      const agent = taskBar.querySelector(".task-bar-agent")!;
      expect(agent.getAttribute("title")).toBe(tooltip);
      expect(agent.textContent).toBe("claude");
      expect(taskBar.textContent).not.toMatch(
        /CyDo|disconnected|connected|processing|ending/i,
      );
      expect(taskBar.lastElementChild?.matches(".theme-toggle")).toBe(true);
    },
  );

  it.each([
    ["placeholder", {}, ""],
    ["draft", { title: "New task" }, "New task"],
    [
      "titled task",
      { tid: 42, title: "Review task", onSetTitle: vi.fn() },
      "Review task",
    ],
  ] as const)(
    "shows loading until tasks load in the %s bar",
    (_view, props, title) => {
      const root = roots.create();
      roots.render(bar({ ...props, tasksLoading: true }), root);

      const taskBar = root.querySelector(".task-bar")!;
      expect(taskBar.querySelector(".task-bar-title")?.textContent).toBe(title);
      const loading = taskBar.querySelector(".task-bar-loading[role=status]");
      expect(loading?.textContent).toBe("Loading…");
      expect(loading?.getAttribute("aria-label")).toBe("Loading task list");
      expect(loading?.getAttribute("title")).toBe("Loading task list");

      roots.render(bar({ ...props, tasksLoading: false }), root);
      expect(taskBar.querySelector(".task-bar-title")?.textContent).toBe(title);
      expect(taskBar.textContent).not.toContain("Loading…");
    },
  );

  it("shares the task-bar pulse and reduced-motion override with the loading badge", () => {
    const stylesheet = document.createElement("style");
    stylesheet.textContent = styles;
    document.head.append(stylesheet);
    try {
      const rules = Array.from(stylesheet.sheet!.cssRules);
      const sharedRule = (rule: CSSRule): rule is CSSStyleRule =>
        rule instanceof CSSStyleRule &&
        rule.selectorText.split(/,\s*/).includes(".task-bar-loading") &&
        rule.selectorText.includes(".task-bar-agent");

      expect(
        rules.some(
          (rule) =>
            sharedRule(rule) && /^task-bar-pulse\b/.test(rule.style.animation),
        ),
      ).toBe(true);
      const reducedMotion = rules.find(
        (rule): rule is CSSMediaRule =>
          rule instanceof CSSMediaRule &&
          rule.conditionText === "(prefers-reduced-motion: reduce)",
      );
      expect(
        Array.from(reducedMotion!.cssRules).some(
          (rule) => sharedRule(rule) && rule.style.animation === "none",
        ),
      ).toBe(true);
    } finally {
      stylesheet.remove();
    }
  });

  it.each([
    ["codex", "Codex", "codex"],
    ["claude", "Claude Code", "claude (Claude Code)"],
  ])(
    "shows the Agent row for %s",
    async (agentName, agentDisplayName, expected) => {
      const root = roots.create();
      roots.render(bar({ tid: 42, agentName, agentDisplayName }), root);
      await act(() => {
        root
          .querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!
          .click();
      });
      expect(root.querySelector(".task-panel-info dd")?.textContent).toBe(
        expected,
      );
    },
  );

  it.each(["claude", "codex", "copilot"] as const)(
    "marks the agent chip with the %s driver",
    (agentDriver) => {
      const root = roots.create();
      const agent = { agentName: "reviewer", agentDriver };
      roots.render(bar(agent), root);

      const chip = root.querySelector(".task-bar-agent");
      expect(chip?.textContent).toBe("reviewer");
      expect(chip?.getAttribute("data-driver")).toBe(agentDriver);
    },
  );

  it.each([true, false])(
    "uses the exported lifecycle slot when alive is %s",
    (alive) => {
      const root = roots.create();
      roots.render(
        bar({
          exportMode: true,
          alive,
          canKill: true,
          onResume: vi.fn(),
          onSetArchived: vi.fn(),
          tasksLoading: true,
        }),
        root,
      );

      const taskBar = root.querySelector(".task-bar")!;
      expect(taskBar.hasAttribute("data-connection")).toBe(false);
      expect(taskBar.querySelector(".task-bar-exported")?.textContent).toBe(
        "Exported",
      );
      expect(taskBar.textContent).not.toContain("Loading…");
      expect(
        taskBar.querySelector(
          ".btn-banner-end, .btn-banner-stop, .btn-banner-resume, .btn-banner-archive",
        ),
      ).toBeNull();
      expect(taskBar.lastElementChild?.matches(".theme-toggle")).toBe(true);
    },
  );

  it.each([
    [true, true, ["Pause", "End", "Kill"]],
    [false, true, ["Pause", "Resume", "Kill"]],
    [false, false, ["Pause", "Resume", "Archive"]],
  ] as const)(
    "shows lifecycle actions for alive=%s and canKill=%s",
    (alive, canKill, actions) => {
      const root = roots.create();
      roots.render(
        bar({
          tid: 42,
          alive,
          canKill,
          onPause: vi.fn(),
          onResume: vi.fn(),
          onSetArchived: vi.fn(),
          onCloseStdin: vi.fn(),
          onKill: vi.fn(),
        }),
        root,
      );
      expect(
        Array.from(
          root.querySelectorAll('.task-bar button[class^="btn-banner-"]'),
          (button) => [
            button.getAttribute("aria-label"),
            button.textContent.trim(),
          ],
        ),
      ).toEqual(actions.map((label) => [label, ""]));
    },
  );

  it.each([
    { alive: true, actions: [".btn-banner-pause", ".btn-banner-end"] },
    { alive: false, actions: [".btn-banner-resume", ".btn-banner-archive"] },
  ])(
    "enables admitted slots without handlers when alive is $alive",
    ({ alive, actions }) => {
      const root = roots.create();
      roots.render(bar({ tid: 42, alive }), root);
      for (const action of actions) {
        expect(root.querySelector(action)).toMatchObject({ disabled: false });
      }
    },
  );

  it.each([false, true])(
    "keeps End in the task bar when paused and endRequested=%s",
    (endRequested) => {
      const root = roots.create();
      const props = {
        tid: 42,
        alive: true,
        canKill: true,
        endRequested,
        onPause: vi.fn(),
        onUnpause: vi.fn(),
        onCloseStdin: vi.fn(),
        onKill: vi.fn(),
      };
      const lifecycleButtons = () =>
        Array.from(
          root.querySelectorAll<HTMLButtonElement>(
            '.task-bar button[class^="btn-banner-"]',
          ),
          (button) => [button.getAttribute("aria-label"), button.disabled],
        );
      const endLabel = endRequested ? "End now" : "End";

      roots.render(bar(props), root);
      expect(lifecycleButtons()).toEqual([
        ["Pause", false],
        [endLabel, false],
        ["Kill", false],
      ]);

      roots.render(
        bar({ ...props, paused: true, stopRefusal: "Task is paused" }),
        root,
      );
      expect(lifecycleButtons()).toEqual([
        ["Pause", false],
        [endLabel, true],
        ["Kill", false],
      ]);
    },
  );

  describe.each(["desktop", "mobile"])("%s pause controls", (layout) => {
    async function renderActions(props: BarProps) {
      const root = roots.create();
      roots.render(bar({ tid: 42, ...props }), root);
      if (layout === "desktop") return root;
      await click(root.querySelector(".task-bar-panel-toggle")!);
      return root.querySelector(".task-panel-mobile-action")!;
    }

    function button(container: Element, label: string) {
      return Array.from(container.querySelectorAll("button")).find(
        (button) => button.getAttribute("aria-label") === label,
      );
    }

    it.each([false, true])(
      "disables the archive action when paused and archived=%s",
      async (archived) => {
        const onSetArchived = vi.fn();
        const actions = await renderActions({
          alive: false,
          archived,
          paused: true,
          archiveRefusal: "Task is paused",
          onSetArchived,
        });

        const archive = button(actions, archived ? "Unarchive" : "Archive");
        expect(archive?.disabled).toBe(true);
        expect(archive?.title).toBe("Task is paused");
        await click(archive!);
        expect(onSetArchived).not.toHaveBeenCalled();
      },
    );

    it("offers Pause next to Kill for an in-flight task", async () => {
      const onPause = vi.fn();
      const actions = await renderActions({
        alive: true,
        canKill: true,
        onPause,
        onKill: vi.fn(),
      });

      expect(button(actions, "Kill")).toBeDefined();
      const pause = button(actions, "Pause");
      expect(pause?.disabled).toBe(false);
      await click(pause!);
      expect(onPause).toHaveBeenCalledOnce();
    });

    it("exposes the server's refusal as the disabled Pause button's native title", async () => {
      const reason = "Agent scope unavailable";
      const onPause = vi.fn();
      const actions = await renderActions({
        alive: true,
        canKill: true,
        onPause,
        pauseRefusal: reason,
      });

      const pause = button(actions, "Pause");
      expect(pause?.disabled).toBe(true);
      expect(pause?.title).toBe(reason);
      await click(pause!);
      expect(onPause).not.toHaveBeenCalled();
    });
  });

  it.each([
    [true, true],
    [true, false],
    [false, false],
    [false, true],
  ])(
    "resumes through the pressed Pause control with alive=%s and canKill=%s",
    async (alive, canKill) => {
      const root = roots.create();
      const onResume = vi.fn();
      const onUnpause = vi.fn();
      roots.render(
        bar({
          tid: 42,
          alive,
          canKill,
          pauseRefusal: "Agent scope unavailable",
          resumeRefusal: "Task is paused",
          paused: true,
          onPause: vi.fn(),
          onResume,
          onUnpause,
          onKill: vi.fn(),
        }),
        root,
      );

      expect(root.querySelector('[role="status"]')).toBeNull();
      const resume = root.querySelector(".btn-banner-resume");
      if (alive) expect(resume).toBeNull();
      else
        expect(resume).toMatchObject({
          disabled: true,
          title: "Task is paused",
        });
      expect(root.querySelector(".btn-banner-stop") !== null).toBe(canKill);
      const pauses =
        root.querySelectorAll<HTMLButtonElement>(".btn-banner-pause");
      expect(pauses).toHaveLength(1);
      const pause = pauses[0]!;
      expect(pause.getAttribute("aria-label")).toBe("Pause");
      expect(pause.getAttribute("aria-pressed")).toBe("true");
      expect(pause.title).toBe("Paused — click to resume");
      expect(pause.disabled).toBe(false);
      await click(pause);
      expect(onUnpause).toHaveBeenCalledOnce();
      expect(onResume).not.toHaveBeenCalled();
    },
  );

  it("orders Pause before Kill in paused mobile task details", async () => {
    const root = roots.create();
    roots.render(
      bar({
        tid: 42,
        alive: true,
        canKill: true,
        paused: true,
        onUnpause: vi.fn(),
        onKill: vi.fn(),
      }),
      root,
    );
    await click(root.querySelector(".task-bar-panel-toggle")!);

    const mobileActions = root.querySelector(".task-panel-mobile-action")!;
    expect(
      Array.from(mobileActions.querySelectorAll("button"), (button) =>
        button.getAttribute("aria-label"),
      ),
    ).toEqual(["Pause", "Kill"]);
  });

  it("explains Kill on a paused task without an agent process", async () => {
    vi.stubGlobal("matchMedia", () => ({
      matches: true,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));
    const root = roots.create();
    roots.render(
      bar({
        tid: 42,
        alive: false,
        canKill: true,
        paused: true,
        onUnpause: vi.fn(),
        onKill: vi.fn(),
      }),
      root,
    );
    await click(root.querySelector(".task-bar-panel-toggle")!);

    const mobileActions = root.querySelector(".task-panel-mobile-action")!;
    expect(mobileActions.textContent).not.toContain("Cancels the paused task");
    await click(mobileActions.querySelector('[aria-label="Kill"]')!);
    expect(
      mobileActions.querySelector('[role="menuitem"]')?.textContent,
    ).toContain("Ends the task");
  });

  it("shows a pressed Unarchive action on an archived task", async () => {
    const root = roots.create();
    const onSetArchived = vi.fn();
    roots.render(
      bar({ tid: 42, alive: false, archived: true, onSetArchived }),
      root,
    );

    const archive = root.querySelector<HTMLButtonElement>(
      ".btn-banner-archive",
    )!;
    expect(archive.getAttribute("aria-label")).toBe("Unarchive");
    expect(archive.getAttribute("aria-pressed")).toBe("true");
    expect(archive.disabled).toBe(false);
    await click(archive);
    expect(onSetArchived).toHaveBeenCalledOnce();
  });

  it.each([
    [true, "Archiving…"],
    [false, "Unarchiving…"],
  ] as const)(
    "disables the pending archive action when archived=%s",
    async (archived, label) => {
      const root = roots.create();
      const onSetArchived = vi.fn();
      roots.render(
        bar({
          tid: 42,
          alive: false,
          archived,
          archiving: true,
          archiveRefusal: "Archive or unarchive is in progress",
          onSetArchived,
        }),
        root,
      );

      const archive = root.querySelector<HTMLButtonElement>(
        ".btn-banner-archive",
      )!;
      expect(archive.getAttribute("aria-label")).toBe(label);
      expect(archive.disabled).toBe(true);
      expect(archive.title).toBe("Archive or unarchive is in progress");
      await click(archive);
      expect(onSetArchived).not.toHaveBeenCalled();
    },
  );

  it("copies the bare task number", async () => {
    const root = roots.create();
    const writeText = vi
      .fn<Clipboard["writeText"]>()
      .mockResolvedValue(undefined);
    const clipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });
    try {
      roots.render(bar({ tid: 42 }), root);
      const id = root.querySelector<HTMLButtonElement>(".task-bar-id")!;
      expect(id.textContent.trim()).toBe("#42");
      await act(async () => {
        id.click();
        await writeText.mock.results[0]!.value;
      });
      expect(writeText).toHaveBeenCalledWith("42");
      expect(id.querySelector('[aria-hidden="true"] svg')).not.toBeNull();
      expect(id.textContent.trim()).toBe("#42");
    } finally {
      if (clipboard) Object.defineProperty(navigator, "clipboard", clipboard);
      else Reflect.deleteProperty(navigator, "clipboard");
    }
  });

  it("uses an ellipsis for the title and retains its full tooltip", () => {
    const root = roots.create();
    roots.render(bar({ title: "A long task title" }), root);
    const title = root.querySelector(".task-bar-title");
    expect(title?.textContent).toBe("A long task title");
    expect(title?.getAttribute("title")).toBe("A long task title");
    expect(styles).toMatch(
      /\.task-bar-title\s*\{[^}]*text-overflow:\s*ellipsis/,
    );
  });

  it("shows an actionable file count only when files are tracked", async () => {
    const root = roots.create();
    const onToggleFiles = vi.fn();
    roots.render(bar({ onToggleFiles }), root);
    expect(root.querySelector(".task-bar-files")).toBeNull();

    roots.render(bar({ trackedFileCount: 2, onToggleFiles }), root);
    const files = root.querySelector<HTMLButtonElement>(
      '[aria-label="Files 2"]',
    )!;
    await act(() => {
      files.click();
    });
    expect(onToggleFiles).toHaveBeenCalledOnce();
  });

  it("exposes the conversation overview toggle and its supplied pressed state", async () => {
    const root = roots.create();
    const onToggleOutline = vi.fn();
    const render = (outlineOpen: boolean) => {
      roots.render(bar({ tid: 42, outlineOpen, onToggleOutline }), root);
    };
    const toggle = () => root.querySelector(".task-bar-outline")!;

    render(false);
    expect(toggle().getAttribute("aria-label")).toBe("Conversation overview");
    expect(toggle().getAttribute("aria-pressed")).toBe("false");
    await click(toggle());
    expect(onToggleOutline).toHaveBeenCalledOnce();
    render(true);
    expect(toggle().getAttribute("aria-pressed")).toBe("true");
  });

  it("uses an SVG icon in the Files button", () => {
    const root = roots.create();
    roots.render(bar({ trackedFileCount: 2 }), root);

    const files = root.querySelector('[aria-label="Files 2"]');
    expect(files?.querySelector(".action-icon svg")).toBeTruthy();
    expect(files?.textContent.trim()).toBe("2");
  });

  it("requests panel changes and renders the supplied open state and settings", async () => {
    const root = roots.create();
    const onOpenChange = vi.fn();
    const settings = h("p", null, "Inherited task settings");
    const render = (open: boolean, modified = false) => {
      roots.render(
        bar({ tid: 42, modified, panel: { open, onOpenChange, settings } }),
        root,
      );
    };

    render(false);
    const toggle = root.querySelector<HTMLButtonElement>(
      ".task-bar-panel-toggle",
    )!;
    await click(toggle);
    expect(onOpenChange).toHaveBeenLastCalledWith(true);
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
    expect(toggle.hasAttribute("data-modified")).toBe(false);
    expect(toggle.querySelector('[aria-hidden="true"] svg')).not.toBeNull();
    expect(toggle.textContent.trim()).toBe("");
    expect(root.querySelector(".task-panel")).toBeNull();

    render(true, true);
    expect(toggle.getAttribute("aria-expanded")).toBe("true");
    expect(toggle.hasAttribute("data-modified")).toBe(true);
    expect(root.querySelector(".task-panel")?.textContent).toContain(
      "Inherited task settings",
    );
    await pressEscape();
    expect(onOpenChange).toHaveBeenLastCalledWith(false);
    expect(toggle.getAttribute("aria-expanded")).toBe("true");

    render(false);
    expect(root.querySelector(".task-panel")).toBeNull();
  });

  async function click(element: Element) {
    await act(() => {
      (element as HTMLElement).click();
    });
  }

  const taskPanel = (root: Element) => root.querySelector(".task-panel")!;
  const taskHeader = (root: Element) =>
    root.querySelector(".task-panel > header")!;
  const headerCompact = (root: Element) =>
    [...taskHeader(root).querySelectorAll("button")].find(
      (button) => button.textContent === "Compact",
    );
  const compactionFocus = (root: Element) =>
    root.querySelector<HTMLInputElement>('[aria-label="Compaction focus"]');

  async function openTaskPanel(root: Element) {
    await click(root.querySelector(".task-bar-panel-toggle")!);
  }

  it.each([
    [true, "Kill"],
    [false, "Archive"],
  ] as const)(
    "puts the mobile action in the header without Compact (alive=%s, action=%s)",
    async (alive, action) => {
      const root = roots.create();
      roots.render(
        bar({
          tid: 42,
          alive,
          canKill: action === "Kill",
          onKill: vi.fn(),
          onSetArchived: vi.fn(),
        }),
        root,
      );
      await openTaskPanel(root);
      expect(headerCompact(root)).toBeUndefined();
      expect(taskPanel(root).textContent).not.toMatch(/\bContext\b/);
      const mobileActions = taskHeader(root).querySelector(
        ".task-panel-mobile-action",
      )!;
      expect(
        Array.from(mobileActions.querySelectorAll("button"), (button) =>
          button.getAttribute("aria-label"),
        ),
      ).toEqual(["Pause", action]);
    },
  );

  it("reveals the Claude focus field and submits trimmed instructions", async () => {
    const root = roots.create();
    const onCompact = vi.fn();
    roots.render(
      bar({
        tid: 42,
        alive: true,
        compact: {
          mechanism: "claude_command",
          instructions: true,
          ready: true,
        },
        onCompact,
      }),
      root,
    );
    await openTaskPanel(root);
    expect(compactionFocus(root)).toBeNull();

    await click(headerCompact(root)!);
    expect(onCompact).not.toHaveBeenCalled();
    const input = compactionFocus(root)!;
    expect(input.placeholder).toBe("Focus (optional)");
    const submit = input.form!.querySelector<HTMLButtonElement>(
      'button[type="submit"]',
    )!;
    expect(submit.textContent).toBe("Compact");

    await act(() => {
      input.value = "  Keep test results  ";
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await click(submit);
    expect(onCompact).toHaveBeenCalledExactlyOnceWith("Keep test results");
    expect(taskPanel(root)).toBeNull();
  });

  it.each(["busy", "paused"] as const)(
    "preserves the focus draft while the task is %s",
    async (blockedBy) => {
      const root = roots.create();
      const onCompact = vi.fn();
      const render = (blocked: boolean) => {
        roots.render(
          bar({
            tid: 42,
            alive: true,
            paused: blocked && blockedBy === "paused",
            compact: {
              mechanism: "claude_command",
              instructions: true,
              ready: !blocked || blockedBy === "paused",
            },
            onCompact,
          }),
          root,
        );
      };

      render(false);
      await openTaskPanel(root);
      await click(headerCompact(root)!);
      const input = compactionFocus(root)!;
      await act(() => {
        input.value = "Keep the review findings";
        input.dispatchEvent(new Event("input", { bubbles: true }));
      });

      render(true);
      expect(headerCompact(root)?.title).toBe(
        blockedBy === "paused"
          ? "Task is paused"
          : "Available when the agent is idle",
      );
      const form = input.form!;
      const submit = form.querySelector<HTMLButtonElement>('[type="submit"]')!;
      expect(compactionFocus(root)).toBe(input);
      expect(input.disabled).toBe(true);
      expect(submit.disabled).toBe(true);
      await act(() => {
        form.dispatchEvent(
          new Event("submit", { bubbles: true, cancelable: true }),
        );
      });
      expect(onCompact).not.toHaveBeenCalled();

      const close = taskHeader(root).querySelector<HTMLButtonElement>(
        '[aria-label="Close task details"]',
      )!;
      close.focus();
      render(false);
      expect(compactionFocus(root)).toBe(input);
      expect(input.disabled).toBe(false);
      expect(input.value).toBe("Keep the review findings");
      expect(document.activeElement).toBe(close);
      await click(submit);
      expect(onCompact).toHaveBeenCalledExactlyOnceWith(
        "Keep the review findings",
      );
    },
  );

  it("compacts directly when focus instructions are unsupported", async () => {
    const root = roots.create();
    const onCompact = vi.fn();
    roots.render(
      bar({
        tid: 42,
        alive: true,
        compact: { mechanism: "codex_native", ready: true },
        onCompact,
      }),
      root,
    );
    await openTaskPanel(root);
    expect(compactionFocus(root)).toBeNull();
    await click(headerCompact(root)!);
    expect(onCompact).toHaveBeenCalledExactlyOnceWith("");
    expect(taskPanel(root)).toBeNull();
    expect(compactionFocus(root)).toBeNull();
  });

  it.each([
    [true, "Available when the agent is idle"],
    [false, "Available while the task is running"],
  ] as const)(
    "disables Compact for alive=%s and explains why only in the tooltip",
    async (alive, reason) => {
      const root = roots.create();
      const onCompact = vi.fn();
      roots.render(
        bar({
          tid: 42,
          alive,
          compact: {
            mechanism: "claude_command",
            instructions: true,
            ready: false,
          },
          onCompact,
        }),
        root,
      );
      await openTaskPanel(root);
      const button = headerCompact(root)!;
      expect(button.disabled).toBe(true);
      expect(button.title).toBe(reason);
      expect(taskPanel(root).textContent).not.toContain(reason);
      expect(button.hasAttribute("aria-describedby")).toBe(false);
      await click(button);
      expect(compactionFocus(root)).toBeNull();
      expect(onCompact).not.toHaveBeenCalled();
    },
  );

  async function typeTitle(input: HTMLInputElement, value: string) {
    await act(() => {
      input.value = value;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    });
  }

  async function pressEscape() {
    await act(() => {
      document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    });
  }

  const titleInput = (root: Element) =>
    root.querySelector<HTMLInputElement>(".task-panel input");

  async function openTitleEditor(root: Element) {
    await click(root.querySelector("button.task-bar-title")!);
    return titleInput(root)!;
  }

  const panelButton = (root: Element, text: string) =>
    [...root.querySelectorAll(".task-panel-title button")].find(
      (button) => button.textContent === text,
    )!;

  const titleBar = (onSetTitle = vi.fn(), title = "Review task") =>
    bar({ tid: 42, title, onSetTitle });

  it("shows the panel title as text until editing is requested", async () => {
    const root = roots.create();
    roots.render(titleBar(), root);
    await click(root.querySelector(".task-bar-panel-toggle")!);
    expect(root.querySelector(".task-panel-title")?.textContent).toContain(
      "Review task",
    );
    expect(titleInput(root)).toBeNull();

    await click(root.querySelector('[aria-label="Edit title"]')!);
    expect(titleInput(root)!.value).toBe("Review task");
    expect(document.activeElement).toBe(titleInput(root));
  });

  it("opens the title editor focused from the bar title", async () => {
    const root = roots.create();
    roots.render(titleBar(), root);
    const input = await openTitleEditor(root);
    expect(input.value).toBe("Review task");
    expect(document.activeElement).toBe(input);
  });

  it("ignores a peer title echo and closes on the write result", async () => {
    const root = roots.create();
    const onSetTitle = vi.fn();
    roots.render(titleBar(onSetTitle), root);
    const input = await openTitleEditor(root);
    await typeTitle(input, "\ufeffRevised title");
    await click(panelButton(root, "Save"));
    expect(onSetTitle).toHaveBeenCalledExactlyOnceWith(
      "\ufeffRevised title",
      expect.any(Function),
    );
    expect(titleInput(root)!.value).toBe("\ufeffRevised title");

    await act(() => {
      roots.render(titleBar(onSetTitle, "\ufeffRevised title"), root);
    });
    expect(titleInput(root)).not.toBeNull();
    await act(() => {
      (onSetTitle.mock.calls[0]![1] as (success: boolean) => void)(true);
    });
    expect(titleInput(root)).toBeNull();
    expect(root.querySelector(".task-panel-title")?.textContent).toContain(
      "Revised title",
    );
  });

  it("labels the disabled title submit button while a save is pending", async () => {
    const root = roots.create();
    const props = { tid: 42, title: "Review task", onSetTitle: vi.fn() };
    roots.render(bar(props), root);
    await openTitleEditor(root);
    roots.render(bar({ ...props, titleSavePending: true }), root);

    const submit = root.querySelector<HTMLButtonElement>(
      '.task-panel-title button[type="submit"]',
    )!;
    expect(submit.textContent).toBe("Saving…");
    expect(submit.disabled).toBe(true);
  });

  it("guards duplicate title submissions until the receipt settles", async () => {
    const root = roots.create();
    const onSetTitle = vi.fn();
    roots.render(titleBar(onSetTitle), root);
    const input = await openTitleEditor(root);
    await click(panelButton(root, "Save"));
    await typeTitle(input, "Edited while waiting");
    await click(panelButton(root, "Save"));
    expect(onSetTitle).toHaveBeenCalledTimes(1);
    await act(() => {
      (onSetTitle.mock.calls[0]![1] as (success: boolean) => void)(false);
    });
    await click(panelButton(root, "Save"));
    expect(onSetTitle).toHaveBeenCalledTimes(2);
  });

  it("a previous receipt does not close a newly opened title editor", async () => {
    const root = roots.create();
    const onSetTitle = vi.fn();
    const updatedTitle = "Revised title";
    roots.render(titleBar(onSetTitle), root);
    const input = await openTitleEditor(root);
    await typeTitle(input, updatedTitle);
    await click(panelButton(root, "Save"));
    await act(() => {
      roots.render(titleBar(onSetTitle, updatedTitle), root);
    });
    await click(panelButton(root, "Cancel"));
    await click(root.querySelector('[aria-label="Edit title"]')!);
    expect(titleInput(root)!.value).toBe(updatedTitle);
    await act(() => {
      (onSetTitle.mock.calls[0]![1] as (success: boolean) => void)(true);
    });
    expect(titleInput(root)).not.toBeNull();
  });

  it("returns to the read-only title when saving it unchanged", async () => {
    const root = roots.create();
    const onSetTitle = vi.fn();
    roots.render(titleBar(onSetTitle), root);
    await openTitleEditor(root);
    await click(panelButton(root, "Save"));
    expect(titleInput(root)).not.toBeNull();
    await act(() => {
      (onSetTitle.mock.calls[0]![1] as (success: boolean) => void)(true);
    });
    expect(titleInput(root)).toBeNull();
    expect(root.querySelector(".task-panel")).not.toBeNull();
    expect(onSetTitle).toHaveBeenCalledExactlyOnceWith(
      "Review task",
      expect.any(Function),
    );
  });

  function titleBarWithModal(onClose?: () => void) {
    return withTaskLinks(
      h(OverlayProvider, {
        children: [
          h(Bar, { tid: 42, title: "Review task", onSetTitle: vi.fn() }),
          onClose &&
            h(Modal, {
              class: "test-modal",
              "aria-label": "Command error",
              onClose,
              children: h("button", { autofocus: true }, "Dismiss"),
            }),
        ],
      }),
    );
  }

  it.each(["button", "backdrop"])(
    "preserves the title editor on a modal %s click",
    async (target) => {
      const root = roots.create();
      const onClose = vi.fn();
      roots.render(titleBarWithModal(), root);
      const input = await openTitleEditor(root);
      await typeTitle(input, "Unsaved title");
      roots.render(titleBarWithModal(onClose), root);

      const dialog = root.querySelector("dialog")!;
      await click(
        target === "button" ? dialog.querySelector("button")! : dialog,
      );

      expect(root.querySelector(".task-panel")).not.toBeNull();
      expect(titleInput(root)?.value).toBe("Unsaved title");
      expect(onClose).toHaveBeenCalledTimes(target === "backdrop" ? 1 : 0);
    },
  );

  it("lets Escape close the task panel after the modal unmounts", async () => {
    const root = roots.create();
    const onClose = vi.fn();
    roots.render(titleBarWithModal(), root);
    await click(root.querySelector(".task-bar-panel-toggle")!);
    expect(root.querySelector(".task-panel")).not.toBeNull();
    roots.render(titleBarWithModal(onClose), root);

    await pressEscape();
    expect(onClose).toHaveBeenCalledOnce();
    expect(root.querySelector(".task-panel")).not.toBeNull();

    roots.render(titleBarWithModal(), root);
    await pressEscape();
    expect(root.querySelector(".task-panel")).toBeNull();
  });

  it.each([
    ["Cancel", (root: Element) => click(panelButton(root, "Cancel"))],
    ["Escape", () => pressEscape()],
  ])("discards the unsaved title on %s", async (_name, discard) => {
    const root = roots.create();
    const onSetTitle = vi.fn();
    roots.render(titleBar(onSetTitle), root);
    const input = await openTitleEditor(root);
    await typeTitle(input, "Unsaved title");
    await discard(root);
    expect(titleInput(root)).toBeNull();
    expect(root.querySelector(".task-panel")).not.toBeNull();
    expect((await openTitleEditor(root)).value).toBe("Review task");
    expect(onSetTitle).not.toHaveBeenCalled();
  });

  it("closes the panel on a second Escape", async () => {
    const root = roots.create();
    roots.render(titleBar(), root);
    await openTitleEditor(root);
    await pressEscape();
    await pressEscape();
    expect(root.querySelector(".task-panel")).toBeNull();
  });

  it.each([
    { name: "click", event: new MouseEvent("click", { bubbles: true }) },
    {
      name: "Escape",
      event: new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    },
  ])("closes on $name before passive effects run", async ({ event }) => {
    const root = roots.create();
    roots.render(bar({ tid: 42 }), root);
    const toggle = root.querySelector<HTMLButtonElement>(
      ".task-bar-panel-toggle",
    )!;

    await act(() => {
      const schedule = Object.getOwnPropertyDescriptor(
        options,
        "debounceRendering",
      )!;
      options.debounceRendering = (flush) => {
        flush();
      };
      try {
        toggle.click();
        expect(root.querySelector(".task-panel")).not.toBeNull();
        document.body.dispatchEvent(event);
        expect(root.querySelector(".task-panel")).toBeNull();
      } finally {
        Object.defineProperty(options, "debounceRendering", schedule);
      }
    });
  });

  it.each([
    [".task-bar-files", "onToggleFiles"],
    [".theme-toggle", "onToggleTheme"],
  ] as const)(
    "closes when %s is clicked and still runs its action",
    async (selector, prop) => {
      const root = roots.create();
      const action = vi.fn();
      roots.render(bar({ tid: 42, trackedFileCount: 1, [prop]: action }), root);
      const toggle = root.querySelector<HTMLButtonElement>(
        ".task-bar-panel-toggle",
      )!;
      await act(() => {
        toggle.click();
      });
      expect(root.querySelector(".task-panel")).not.toBeNull();

      await act(() => {
        root.querySelector<HTMLButtonElement>(selector)!.click();
      });
      expect(root.querySelector(".task-panel")).toBeNull();
      expect(action).toHaveBeenCalledOnce();
    },
  );

  it("updates the open panel with details from the latest session init", async () => {
    const root = roots.create();
    const init = {
      type: "session/init",
      agent: "claude",
      model: "sonnet",
      agent_version: "1.0.0",
      session_id: "session-42",
      cwd: "/worktree",
      permission_mode: "acceptEdits",
      tools: ["Read"],
      mcp_servers: [
        { name: "project-mcp", state: "connected", native_status: "connected" },
      ],
    } as const;
    const props = { tid: 42, taskType: "implement", cost: 0.25 };
    const beforeInit = reduceMessage(makeTaskState(42), {
      type: "session/metadata",
      model: "haiku",
    });
    roots.render(bar({ ...props, model: beforeInit.model }), root);
    await act(() => {
      root.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!.click();
    });
    const panel = root.querySelector(".task-panel")!;
    expect(panel.textContent).toContain("haiku");
    expect(panel.querySelector("details")).toBeNull();

    const first = reduceMessage(beforeInit, {
      ...init,
      tools: [...init.tools],
      mcp_servers: [...init.mcp_servers],
    });
    roots.render(
      bar({ ...props, sessionInfo: first.sessionInfo, model: first.model }),
      root,
    );
    expect(panel.textContent).toContain("sonnet");
    expect(panel.textContent).toContain("implement");
    expect(panel.textContent).toContain("$0.2500");
    const session = panel.querySelector("details")!;
    expect(session.querySelector("summary")?.textContent).toBe("Session");
    for (const value of [
      "1.0.0",
      "/worktree",
      "acceptEdits",
      "Read",
      "project-mcp",
    ]) {
      expect(session.textContent).toContain(value);
    }

    const second = reduceMessage(first, {
      ...init,
      agent_version: "2.0.0",
      tools: [],
      mcp_servers: [],
    });
    roots.render(
      bar({ ...props, sessionInfo: second.sessionInfo, model: second.model }),
      root,
    );
    expect(panel.querySelector("details")?.textContent).toContain("2.0.0");
    expect(panel.querySelector("details")?.textContent).not.toContain("1.0.0");
  });
});
