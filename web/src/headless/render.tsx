import { parse } from "node-html-parser";
import renderToString from "preact-render-to-string";
import { OverlayProvider } from "../overlay";
import { DevModeContext } from "../devMode";
import type { HarnessClient } from "./client";

type RenderClient = Pick<
  HarnessClient,
  "connected" | "draftStore" | "devMode" | "tasks"
>;

// CSSOM's identifier serialization, needed by Sidebar and TaskTypeIcon
// when they compute class selectors for their icon mask rules.
function escapeCssIdentifier(...args: unknown[]): string {
  const [text] = args;
  if (args.length !== 1 || typeof text !== "string")
    throw new Error("Expected one string in CSS.escape");
  return text.replace(/[\s\S]/g, (char, index: number) => {
    const code = char.charCodeAt(0);
    if (code === 0) return "\uFFFD";
    const digit = code >= 0x30 && code <= 0x39;
    if (
      code < 0x20 ||
      code === 0x7f ||
      (digit && (index === 0 || (index === 1 && text[0] === "-")))
    )
      return `\\${code.toString(16)} `;
    if (char === "-" && text.length === 1) return "\\-";
    if (digit || code >= 0x80 || /[a-zA-Z_-]/.test(char)) return char;
    return `\\${char}`;
  });
}

function narrowBrowserSurface<T extends object>(
  name: string,
  surface: T,
  textWritable = false,
): T {
  return new Proxy(surface, {
    get(target, property, receiver) {
      if (!Object.hasOwn(target, property))
        throw new Error(
          `Unsupported render probe access: ${name}.${String(property)}`,
        );
      return Reflect.get(target, property, receiver);
    },
    set(target, property, value, receiver) {
      if (
        !textWritable ||
        property !== "textContent" ||
        typeof value !== "string"
      )
        throw new Error(
          `Unsupported render probe write: ${name}.${String(property)}`,
        );
      return Reflect.set(target, property, value, receiver);
    },
  });
}

if (typeof CSS === "undefined") {
  // InputBox.tsx:14 checks this exact query during module evaluation.
  Object.assign(globalThis, {
    CSS: narrowBrowserSurface("CSS", {
      supports(...args: unknown[]) {
        if (
          args.length !== 2 ||
          args[0] !== "field-sizing" ||
          args[1] !== "content"
        )
          throw new Error("Unsupported render probe CSS.supports query");
        return false;
      },
      escape: escapeCssIdentifier,
    }),
  });
}
if (typeof document === "undefined") {
  // ensureIconStyles and ensureRelationIconStyles inject CSS into head.
  // Their styles are outside the parsed subtree and irrelevant to its markup.
  const styles = new WeakSet();
  Object.assign(globalThis, {
    document: narrowBrowserSurface("document", {
      head: narrowBrowserSurface("document.head", {
        appendChild(...args: unknown[]) {
          const [node] = args;
          if (
            args.length !== 1 ||
            typeof node !== "object" ||
            node === null ||
            !styles.has(node)
          )
            throw new Error(
              "Expected a render probe style in document.head.appendChild",
            );
          return node;
        },
      }),
      createElement(...args: unknown[]) {
        const [tag] = args;
        if (args.length !== 1 || tag !== "style")
          throw new Error(`Unsupported render probe element: ${String(tag)}`);
        const style = narrowBrowserSurface("style", { textContent: "" }, true);
        styles.add(style);
        return style;
      },
    }),
  });
}
const [{ SessionView }, { Sidebar }, { TaskLinkContext }] = await Promise.all([
  import("../components/SessionView"),
  import("../components/Sidebar"),
  import("../components/TaskLink"),
]);

const unexpectedInteraction = () => {
  throw new Error("The render probe cannot invoke browser event handlers");
};

function getTaskHref(...args: unknown[]) {
  const [id] = args;
  if (args.length !== 1 || typeof id !== "string" || id.length === 0)
    throw new Error("Expected one task ID in the render probe route");
  return "/task/" + id;
}

export function renderTaskPane(client: RenderClient, tid: number) {
  const { connected, devMode, draftStore, tasks } = client;
  if (devMode === undefined)
    throw new Error("Cannot render before server_status sets devMode");
  const task = tasks.get(tid);
  if (!task) throw new Error(`Cannot render missing task ${tid}`);
  // app.tsx:547–585 mounts the selected ordinary task pane. Only event
  // handlers are stubbed, including Archive, whose presence is meaningful.
  // The task list is loaded and dark theme is fixed for this probe.
  const heicConversion = { available: false };
  const pane = parse(
    renderToString(
      <OverlayProvider>
        <DevModeContext.Provider value={devMode}>
          <TaskLinkContext.Provider
            value={{
              tasks: new Map(
                [...tasks.values()].map((task) => [task.uuid, task]),
              ),
              getTask: (taskTid) => tasks.get(taskTid),
              getTaskHref,
              taskTypes: [],
            }}
          >
            <SessionView
              task={task}
              connectionStatus={connected ? "connected" : "disconnected"}
              tasksLoading={false}
              isActive
              onSend={unexpectedInteraction}
              onInterrupt={unexpectedInteraction}
              onStop={unexpectedInteraction}
              onCloseStdin={unexpectedInteraction}
              onResume={unexpectedInteraction}
              onPromote={unexpectedInteraction}
              onFork={unexpectedInteraction}
              onUndo={unexpectedInteraction}
              onUnsend={unexpectedInteraction}
              onBackgroundToolCall={unexpectedInteraction}
              onApproveRetry={unexpectedInteraction}
              onUndoConfirm={unexpectedInteraction}
              onUndoDismiss={unexpectedInteraction}
              onClearInputDraft={unexpectedInteraction}
              ordinaryDraftStore={draftStore}
              onSaveDraft={unexpectedInteraction}
              theme="dark"
              onToggleTheme={unexpectedInteraction}
              onToggleSidebar={unexpectedInteraction}
              onSetArchived={unexpectedInteraction}
              onAskUserResponse={unexpectedInteraction}
              onPermissionPromptResponse={unexpectedInteraction}
              onPermissionPromptCancelTimeout={unexpectedInteraction}
              onEditMessage={unexpectedInteraction}
              onEditRawEvent={unexpectedInteraction}
              heicConversion={heicConversion}
              getHeicConversion={() => heicConversion}
            />
          </TaskLinkContext.Provider>
        </DevModeContext.Provider>
      </OverlayProvider>,
    ),
    { blockTextElements: { script: true, noscript: true, style: true } },
  );
  // InputBox's effect applies the draft and clears task.inputDraft. A
  // still-pending draft means the initial SSR composer is not authoritative.
  if (task.inputDraft && pane.querySelector(".input-textarea"))
    throw new Error(
      `Cannot render composer for task ${tid}: pending InputBox draft recovery effect`,
    );
  return pane;
}

export function renderSidebar(client: RenderClient) {
  // app.tsx:456–480 renders project-scoped tasks. The cell has one
  // workspace/project and the reload starts without a selected task.
  // Use the wide layout with no active filter, attention, or local expansion.
  return parse(
    renderToString(
      <OverlayProvider>
        <Sidebar
          tasks={[...client.tasks]
            .sort(([a], [b]) => a - b)
            .map(([tid, task]) => ({
              ...task,
              tid,
              hasMessages: task.messages.length > 0,
            }))}
          tasksLoading={false}
          activeTaskId={null}
          attention={new Set()}
          onSelectTask={unexpectedInteraction}
          onNewTask={unexpectedInteraction}
          newTaskHref="/"
          showBackButton
          onBack={unexpectedInteraction}
          backHref="/"
          getTaskHref={getTaskHref}
          taskTypes={[]}
          visible
          onOpenSearch={unexpectedInteraction}
          onArchive={unexpectedInteraction}
        />
      </OverlayProvider>,
    ),
  );
}

export function all(
  root: ReturnType<typeof parse>,
  selector: string,
  hasText?: string,
) {
  return root
    .querySelectorAll(selector)
    .filter(
      (node) => hasText === undefined || node.textContent.includes(hasText),
    );
}

export function one(
  root: ReturnType<typeof parse>,
  selector: string,
  hasText?: string,
) {
  const matches = all(root, selector, hasText);
  if (matches.length > 1)
    throw new Error(
      `Expected one match for ${selector}, found ${matches.length}`,
    );
  return matches[0];
}
