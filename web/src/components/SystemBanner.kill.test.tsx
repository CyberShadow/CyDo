// @vitest-environment jsdom

import { useState } from "preact/hooks";
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import { OverlayProvider } from "../overlay";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type TaskState } from "../types";
import { taskBarFixture } from "../testFixtures/taskBar";
import type { TaskBarInputs } from "../taskBarSlots";
import { SystemBanner } from "./SystemBanner";

const roots = ownedRoots();
const scopeDetail = "SIGKILL the Claude process";

type BannerProps = Parameters<typeof SystemBanner>[0];
type Scenario = Partial<BannerProps> & Partial<TaskBarInputs>;

function Banner(props: BannerProps) {
  const [open, onOpenChange] = useState(false);
  return <SystemBanner {...props} panel={{ open, onOpenChange }} />;
}

function child(tid: number, overrides: Partial<TaskState> = {}): TaskState {
  return { ...makeTaskState(tid), parentTid: 42, canKill: true, ...overrides };
}

function setup(
  children: TaskState[] = [],
  props: Scenario = {},
  mobile = false,
) {
  vi.stubGlobal("matchMedia", () => ({
    matches: mobile,
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
  }));
  const root = roots.create();
  const onKill = vi.fn();
  const render = (updates: Scenario = {}, descendants = children) => {
    const {
      alive = true,
      canKill = true,
      paused = false,
      ...banner
    } = { ...props, ...updates };
    roots.render(
      withTaskLinks(
        <OverlayProvider>
          <Banner
            connectionStatus="connected"
            tasksLoading={false}
            theme="dark"
            onToggleTheme={vi.fn()}
            tid={42}
            bar={{
              pane: "task",
              inputs: taskBarFixture({ alive, canKill, paused }),
            }}
            killScope={scopeDetail}
            onKill={onKill}
            {...banner}
          />
        </OverlayProvider>,
        { tasks: new Map(descendants.map((task) => [task.uuid, task])) },
      ),
      root,
    );
  };
  render();

  const trigger = (container: ParentNode = root) =>
    container.querySelector<HTMLButtonElement>('[aria-label="Kill"]')!;
  const menu = () => root.querySelector('[role="menu"]');
  const items = () =>
    Array.from(
      menu()!.querySelectorAll<HTMLButtonElement>('[role="menuitem"]'),
    );
  const openMenu = async (container?: ParentNode) => {
    const button = trigger(container);
    expect(button).toBeInstanceOf(HTMLButtonElement);
    expect(button.getAttribute("aria-haspopup")).toBe("menu");
    await click(button);
    expect(button.getAttribute("aria-expanded")).toBe("true");
    expect(onKill).not.toHaveBeenCalled();
  };

  return { root, render, onKill, trigger, menu, items, openMenu };
}

async function click(element: HTMLElement) {
  await act(() => {
    element.click();
  });
}

async function escape(target: Element) {
  await act(() => {
    target.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    );
  });
}

it("offers only Kill task for a leaf and sends task scope on selection", async () => {
  const { openMenu, items, menu, onKill } = setup();

  await openMenu();
  const [item] = items();
  expect(items()).toHaveLength(1);
  expect(item!.textContent).toContain("Kill task");
  expect(item!.textContent).toContain(scopeDetail);
  await click(item!);

  expect(onKill).toHaveBeenCalledExactlyOnceWith("task");
  expect(menu()).toBeNull();
});

it("describes a session-less task kill", async () => {
  const { openMenu, items } = setup([], { alive: false, killScope: undefined });

  await openMenu();

  expect(items()[0]!.textContent).toContain("Ends the task");
});

it.each([
  [
    [child(43, { alive: true }), child(44, { paused: true }), child(45)],
    "Also kills 3 descendant tasks (1 running, 1 paused, 1 not started)",
  ],
  [[child(43)], "Also kills 1 descendant task (1 not started)"],
] as const)(
  "describes the subtree and sends subtree scope on selection (%#)",
  async (children, detail) => {
    const { openMenu, items, menu, onKill } = setup([...children]);

    await openMenu();
    const [, subtree] = items();
    expect(items()).toHaveLength(2);
    expect(subtree!.textContent).toContain("Kill task and children");
    expect(subtree!.textContent).toContain(detail);
    await click(subtree!);

    expect(onKill).toHaveBeenCalledExactlyOnceWith("subtree");
    expect(menu()).toBeNull();
  },
);

it("offers only Kill children for a finished parent with killable descendants", async () => {
  const { openMenu, items, menu, onKill } = setup(
    [child(43, { alive: true })],
    { canKill: false, alive: false, killScope: undefined },
  );

  await openMenu();
  const [item] = items();
  expect(items()).toHaveLength(1);
  expect(item!.textContent).toContain("Kill children");
  await click(item!);

  expect(onKill).toHaveBeenCalledExactlyOnceWith("subtree");
  expect(menu()).toBeNull();
});

it.each(["Escape", "outside click"])(
  "dismisses on %s without killing",
  async (action) => {
    const { openMenu, menu, onKill, trigger } = setup();

    await openMenu();
    if (action === "Escape") await escape(menu()!);
    else await click(document.body);

    expect(menu()).toBeNull();
    expect(trigger().getAttribute("aria-expanded")).toBe("false");
    expect(onKill).not.toHaveBeenCalled();
  },
);

it("keeps the mobile task panel open on the first Escape", async () => {
  const { root, openMenu, menu, onKill } = setup([], {}, true);
  const panel = () => root.querySelector(".task-panel");
  await click(root.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!);
  await openMenu(panel()!);

  await escape(menu()!);

  expect(menu()).toBeNull();
  expect(panel()).not.toBeNull();
  expect(onKill).not.toHaveBeenCalled();

  await escape(panel()!);
  expect(panel()).toBeNull();
});

it("shows the kill description in the paused mobile menu", async () => {
  const { root, openMenu, items } = setup([], { paused: true }, true);
  await click(root.querySelector<HTMLButtonElement>(".task-bar-panel-toggle")!);
  const panel = root.querySelector(".task-panel")!;
  expect(panel.textContent).not.toContain("Kills the agent process");

  await openMenu(panel);

  expect(items()[0]!.textContent).toContain(scopeDetail);
});

it.each([
  ["switching tasks", { tid: 46 }],
  ["losing kill eligibility", { canKill: false }],
] as const)("closes an open menu when %s", async (_reason, updates) => {
  const { openMenu, render, menu, onKill } = setup();

  await openMenu();
  render(updates);

  expect(menu()).toBeNull();
  expect(onKill).not.toHaveBeenCalled();
});

it("restores focus to the same trigger when only a child remains killable", async () => {
  const { openMenu, render, menu, items, trigger } = setup([child(43)]);
  await openMenu();
  const originalTrigger = trigger();
  items()[0]!.focus();
  expect(document.activeElement).toBe(items()[0]);

  render({ canKill: false, alive: false });

  expect(menu()).toBeNull();
  expect(trigger()).toBe(originalTrigger);
  expect(document.activeElement).toBe(originalTrigger);
  await openMenu();
  expect(items()).toHaveLength(1);
  expect(items()[0]!.textContent).toContain("Kill children");
});

it("preserves focus outside the menu when the parent loses eligibility", async () => {
  const { openMenu, render, menu, root, trigger } = setup([child(43)]);
  await openMenu();
  const outside = root.querySelector<HTMLButtonElement>(".theme-toggle")!;
  outside.focus();

  render({ canKill: false, alive: false });

  expect(menu()).toBeNull();
  expect(trigger().getAttribute("aria-expanded")).toBe("false");
  expect(document.activeElement).toBe(outside);
});

it.each(["menu item", "outside control"])(
  "preserves keyboard focus from the %s when the last descendant ends",
  async (focus) => {
    const { openMenu, render, menu, items, root } = setup([child(43)]);
    await openMenu();
    const outside = root.querySelector<HTMLButtonElement>(".theme-toggle")!;
    (focus === "menu item" ? items()[1]! : outside).focus();

    render({}, [child(43, { canKill: false })]);

    expect(items()).toHaveLength(1);
    expect(document.activeElement).toBe(
      focus === "menu item" ? menu() : outside,
    );
  },
);

it("returns focus to Task details when the last eligible action disappears", async () => {
  const { openMenu, render, menu, items, root, trigger } = setup([child(43)], {
    canKill: false,
    alive: false,
  });
  await openMenu();
  items()[0]!.focus();
  expect(document.activeElement).toBe(items()[0]);

  render({}, [child(43, { canKill: false })]);

  expect(menu()).toBeNull();
  expect(trigger()).toBeNull();
  expect(document.activeElement).toBe(
    root.querySelector(".task-bar-panel-toggle"),
  );
});
