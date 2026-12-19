import { h, options, render, type VNode } from "preact";
import { act } from "preact/test-utils";
import { LocationProvider } from "preact-iso";
import { expect, onTestFinished, vi } from "vitest";
import type { Connection } from "../connection";
import { stubIntersectionObserver } from "./controlledIntersectionObserver";

export class MockConnection {
  onControlMessage!: NonNullable<Connection["onControlMessage"]>;
  onTaskMessage!: NonNullable<Connection["onTaskMessage"]>;
  onStatusChange!: NonNullable<Connection["onStatusChange"]>;

  requestHistory = vi.fn<Connection["requestHistory"]>(() => true);
  unsubscribeHistory = vi.fn<Connection["unsubscribeHistory"]>(() => true);
  setAskUserDraft = vi.fn<Connection["setAskUserDraft"]>();
  setPermissionDraft = vi.fn<Connection["setPermissionDraft"]>();
  sendAgentDialogResponse = vi.fn<Connection["sendAgentDialogResponse"]>();
  sendAskUserResponse = vi.fn<Connection["sendAskUserResponse"]>();
  createTask = vi.fn<Connection["createTask"]>();
  writeComposer = vi.fn<Connection["writeComposer"]>(() => true);
  recallOutboxItem = vi.fn<Connection["recallOutboxItem"]>(() => true);
  sendSuggestionOutcome = vi.fn<Connection["sendSuggestionOutcome"]>();
  requestTaskTypes = vi.fn<Connection["requestTaskTypes"]>();
  requestTaskPrompts = vi.fn<Connection["requestTaskPrompts"]>();

  connect() {
    this.onStatusChange("connected");
  }

  disconnect() {}
}

function replaceProperty(target: object, key: PropertyKey, value: unknown) {
  const descriptor = Object.getOwnPropertyDescriptor(target, key);
  Object.defineProperty(target, key, {
    configurable: true,
    writable: true,
    enumerable: descriptor?.enumerable ?? true,
    value,
  });
  return () => {
    if (descriptor) Object.defineProperty(target, key, descriptor);
    else Reflect.deleteProperty(target, key);
  };
}

function countRenders() {
  const hooks = options as {
    __r?: (vnode: VNode) => void;
    vnode?: (vnode: VNode) => void;
  };
  const previousRender = hooks.__r;
  const previousVNode = hooks.vnode;
  let renders = new Map<string, number>();
  let rowBuilds = 0;

  const restoreRender = replaceProperty(hooks, "__r", (vnode: VNode) => {
    if (typeof vnode.type === "function") {
      const name = vnode.type.name.replace(
        /^(DocumentTitleSync|Sidebar|SidebarItem|MessageView|SystemBanner|WelcomePage|SearchPopup|SessionViewInner|TranscriptHost|ComposerArea|AskUserFormHost|PermissionPromptFormHost|DraftSessionHost|DraftSessionView)2$/,
        "$1",
      );
      renders.set(name, (renders.get(name) ?? 0) + 1);
    }
    previousRender?.(vnode);
  });
  const restoreVNode = replaceProperty(hooks, "vnode", (vnode: VNode) => {
    // compat.memo creates the outer vnode with displayName "Memo(MessageView)".
    // Count that allocation rather than the inner vnode created during render.
    if (
      typeof vnode.type === "function" &&
      /^Memo\(MessageView2?\)$/.test(
        (vnode.type as { displayName?: string }).displayName ?? "",
      )
    ) {
      rowBuilds++;
    }
    previousVNode?.(vnode);
  });

  onTestFinished(() => {
    restoreVNode();
    restoreRender();
  });

  return () => {
    const counts = {
      DocumentTitleSync: renders.get("DocumentTitleSync") ?? 0,
      App: renders.get("App") ?? 0,
      AppContent: renders.get("AppContent") ?? 0,
      Sidebar: renders.get("Sidebar") ?? 0,
      SidebarItem: renders.get("SidebarItem") ?? 0,
      SystemBanner: renders.get("SystemBanner") ?? 0,
      WelcomePage: renders.get("WelcomePage") ?? 0,
      SearchPopup: renders.get("SearchPopup") ?? 0,
      TaskLink: renders.get("TaskLink") ?? 0,
      SessionViewInner: renders.get("SessionViewInner") ?? 0,
      MessageView: renders.get("MessageView") ?? 0,
      rowBuilds,
      TranscriptHost: renders.get("TranscriptHost") ?? 0,
      ComposerArea: renders.get("ComposerArea") ?? 0,
      AskUserFormHost: renders.get("AskUserFormHost") ?? 0,
      PermissionPromptFormHost: renders.get("PermissionPromptFormHost") ?? 0,
      PermissionPromptForm: renders.get("PermissionPromptForm") ?? 0,
      DraftSessionHost: renders.get("DraftSessionHost") ?? 0,
      DraftSessionView: renders.get("DraftSessionView") ?? 0,
      AskUserForm: renders.get("AskUserForm") ?? 0,
    };
    renders = new Map();
    rowBuilds = 0;
    return counts;
  };
}

export async function mountAppForRenderCounts(path: string, app: VNode) {
  const previousPath = location.href;
  const previousTitle = document.title;
  const previousState: unknown = history.state;
  history.replaceState(null, "", path);
  const frames = new Map<number, FrameRequestCallback>();
  let frameId = 0;
  const restoreStubs: (() => void)[] = [];
  const stubGlobal = (key: string | symbol, value: unknown) => {
    restoreStubs.push(replaceProperty(globalThis, key, value));
  };
  stubGlobal("scrollTo", () => {});
  stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
    frames.set(++frameId, callback);
    return frameId;
  });
  stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
  const observed = stubIntersectionObserver(stubGlobal);
  const pendingLayout = new Map<object, () => void>();
  stubGlobal(
    "ResizeObserver",
    class implements ResizeObserver {
      private readonly targets = new Set<Element>();

      constructor(private readonly callback: ResizeObserverCallback) {}

      observe(target: Element) {
        this.targets.add(target);
        pendingLayout.set(this, () => {
          this.callback([], this);
        });
      }

      unobserve(target: Element) {
        this.targets.delete(target);
        if (this.targets.size === 0) pendingLayout.delete(this);
      }

      disconnect() {
        this.targets.clear();
        pendingLayout.delete(this);
      }
    },
  );
  stubGlobal(
    "SharedWorker",
    class {
      port = { start() {}, postMessage() {} };
    },
  );
  stubGlobal(
    "URL",
    class extends URL {
      static createObjectURL() {
        return "blob:cydo-test";
      }
    },
  );
  restoreStubs.push(
    replaceProperty(Element.prototype, "scrollIntoView", () => {}),
  );

  const root = document.createElement("div");
  document.body.append(root);
  const takeCounts = countRenders();
  onTestFinished(async () => {
    try {
      await act(() => {
        render(null, root);
      });
    } finally {
      root.remove();
      document.title = previousTitle;
      history.replaceState(previousState, "", previousPath);
      for (const restore of restoreStubs.reverse()) restore();
    }
  });

  async function flushPublication(deliver: () => void) {
    await act(() => {
      const before = new Set(frames.keys());
      deliver();
      const scheduled = [...frames].filter(([id]) => !before.has(id));
      expect(scheduled).toHaveLength(1);
      const [id, callback] = scheduled[0]!;
      frames.delete(id);
      callback(0);
    });
  }

  await act(() => {
    render(h(LocationProvider, null, app), root);
  });

  async function stepFrame(beforeLayout?: () => void) {
    await act(() => {
      for (const [id, callback] of [...frames]) {
        if (frames.delete(id)) callback(performance.now());
      }
      beforeLayout?.();
    });
    await act(() => {
      for (const [observer, callback] of [...pendingLayout]) {
        if (pendingLayout.delete(observer)) callback();
      }
    });
  }

  return { root, flushPublication, takeCounts, observed, stepFrame };
}
