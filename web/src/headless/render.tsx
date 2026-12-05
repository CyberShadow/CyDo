import { collectInputDraftTids } from "../ordinaryDraftStore";
import { createDraftImageUploads } from "../draftImageUploads";
import { TaskStore } from "../taskStore";
import { TaskStoreContext } from "../useTaskStore";
import renderToString from "preact-render-to-string";
import { OverlayProvider } from "../overlay";
import { DevModeContext } from "../devMode";
import { buildProjectHref } from "../routing";
import {
  locatorView,
  navigationIdentity,
  ProbeView,
  type ProbeLocator,
} from "./locator";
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
const [{ SessionView }, { Sidebar }, { TaskLinkContext }, { WelcomePage }] =
  await Promise.all([
    import("../components/SessionView"),
    import("../components/Sidebar"),
    import("../components/TaskLink"),
    import("../components/WelcomePage"),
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

function taskMarkup(client: RenderClient, tid: number) {
  const { connected, devMode, draftStore, tasks } = client;
  if (devMode === undefined)
    throw new Error("Cannot render before server_status sets devMode");
  const task = tasks.get(tid);
  if (!task) throw new Error(`Cannot render missing task ${tid}`);
  // app.tsx:547–585 mounts the selected ordinary task pane. Only event
  // handlers are stubbed, including Archive, whose presence is meaningful.
  // The task list is loaded and dark theme is fixed for this probe.
  const heicConversion = { available: false };
  const sessionMarkup = (
    <SessionView
      task={task}
      connectionStatus={connected ? "connected" : "disconnected"}
      tasksLoading={false}
      isActive
      onSend={unexpectedInteraction}
      onInterrupt={unexpectedInteraction}
      onKill={unexpectedInteraction}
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
      onAcknowledgeRecoveredDrafts={unexpectedInteraction}
      ordinaryDraftStore={draftStore}
      draftImageUploads={createDraftImageUploads(unexpectedInteraction)}
      onSaveDraft={unexpectedInteraction}
      theme="dark"
      onToggleTheme={unexpectedInteraction}
      onToggleSidebar={unexpectedInteraction}
      onSetArchived={unexpectedInteraction}
      onAskUserDraftEdit={unexpectedInteraction}
      onAskUserDraftSave={unexpectedInteraction}
      onAskUserResponse={unexpectedInteraction}
      onPermissionDraftEdit={unexpectedInteraction}
      onPermissionDraftSave={unexpectedInteraction}
      onPermissionPromptResponse={unexpectedInteraction}
      onPermissionPromptCancelTimeout={unexpectedInteraction}
      onEditMessage={unexpectedInteraction}
      onEditRawEvent={unexpectedInteraction}
      heicConversion={heicConversion}
      getHeicConversion={() => heicConversion}
    />
  );
  const tasksByUuid = new Map(
    Array.from(tasks.values(), (task) => [task.uuid, task]),
  );
  const store = new TaskStore();
  store.publish(tasksByUuid, "always");
  return renderToString(
    <OverlayProvider>
      <DevModeContext.Provider value={devMode}>
        <TaskStoreContext.Provider value={store}>
          <TaskLinkContext.Provider
            value={{
              tasks: tasksByUuid,
              getTask: (taskTid) => tasks.get(taskTid),
              getTaskHref,
              taskTypes: [],
            }}
          >
            <div class="app has-sidebar">
              {sidebarMarkup(client, String(tid))}
              <div data-tid={tid} style={{ display: "contents" }}>
                {sessionMarkup}
              </div>
            </div>
          </TaskLinkContext.Provider>
        </TaskStoreContext.Provider>
      </DevModeContext.Provider>
    </OverlayProvider>,
  );
}

function sidebarMarkup(client: RenderClient, activeTaskId: string | null) {
  // app.tsx:456–480 renders project-scoped tasks. The cell has one
  // workspace/project and the reload starts without a selected task.
  // Use the wide layout with no active filter, attention, or local expansion.
  return (
    <Sidebar
      tasks={[...client.tasks]
        .sort(([a], [b]) => a - b)
        .map(([tid, task]) => ({
          ...task,
          tid,
          hasMessages: task.messages.length > 0,
        }))}
      tasksLoading={false}
      activeTaskId={activeTaskId}
      attention={new Set()}
      inputDraftTids={collectInputDraftTids(
        client.tasks.values(),
        client.draftStore,
      )}
      readInputDraft={(tid) => {
        const task = client.tasks.get(tid)!;
        return client.draftStore.read(task.uuid) ?? task.serverDraft ?? "";
      }}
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
  );
}

function latestWorkspaces(client: Pick<HarnessClient, "frames">) {
  const workspaceList = client.frames
    .filter((frame) => "type" in frame && frame.type === "workspaces_list")
    .at(-1);
  if (!workspaceList)
    throw new Error("Cannot render WelcomePage before workspaces_list");
  return workspaceList.workspaces;
}

function projectTaskHref(
  workspaces: ReturnType<typeof latestWorkspaces>,
  task: ReturnType<HarnessClient["tasks"]["get"]>,
  tid: string,
) {
  const workspace = workspaces.find(({ name }) => name === task?.workspace);
  const project = workspace?.projects.find(
    ({ path }) => path === task?.projectPath,
  );
  return workspace && project
    ? `${buildProjectHref(workspace.name, project.name)}/task/${tid}`
    : undefined;
}

function welcomeMarkup(
  client: Pick<HarnessClient, "frames" | "tasks" | "draftStore">,
) {
  const workspaces = latestWorkspaces(client);
  const tasksByUuid = new Map(
    Array.from(client.tasks.values(), (task) => [task.uuid, task]),
  );
  const store = new TaskStore();
  store.publish(tasksByUuid, "always");
  return renderToString(
    <TaskStoreContext.Provider value={store}>
      <OverlayProvider>
        <div class="app welcome-page-container">
          <WelcomePage
            workspaces={workspaces}
            tasks={tasksByUuid}
            tasksLoaded
            attention={new Set()}
            inputDraftTids={collectInputDraftTids(
              client.tasks.values(),
              client.draftStore,
            )}
            readInputDraft={(tid) => {
              const task = client.tasks.get(tid)!;
              return (
                client.draftStore.read(task.uuid) ?? task.serverDraft ?? ""
              );
            }}
            onNavigateToProject={unexpectedInteraction}
            getProjectHref={buildProjectHref}
            getTaskHref={(id) =>
              projectTaskHref(workspaces, client.tasks.get(Number(id)), id) ??
              getTaskHref(id)
            }
            taskTypes={[]}
            notices={{}}
            onRefreshWorkspaces={unexpectedInteraction}
            scanState="idle"
          />
        </div>
      </OverlayProvider>
    </TaskStoreContext.Provider>,
  );
}

const navigation = new WeakMap<
  ProbeView,
  { client: HarnessClient; welcome: boolean }
>();

export function taskView(client: HarnessClient, tid: number) {
  const view = new ProbeView(
    client.waitFor.bind(client),
    () => taskMarkup(client, tid),
    `div[data-tid="${tid}"]`,
    (document) => {
      // Initial SSR markup cannot represent InputBox's draft recovery effect.
      if (
        client.tasks.get(tid)?.recoveredDrafts.length &&
        document.querySelector(".input-textarea")
      )
        throw new Error(
          `Cannot render composer for task ${tid}: pending InputBox draft recovery effect`,
        );
    },
  );
  navigation.set(view, { client, welcome: false });
  return view;
}

export function messageListView(client: HarnessClient, tid: number) {
  return new ProbeView(
    client.waitFor.bind(client),
    () => taskMarkup(client, tid),
    `div[data-tid="${tid}"]`,
    undefined,
    ".message-list",
  );
}

export function welcomeView(client: HarnessClient) {
  const view = new ProbeView(client.waitFor.bind(client), () =>
    welcomeMarkup(client),
  );
  navigation.set(view, { client, welcome: true });
  return view;
}

export async function follow(link: ProbeLocator, tid: number) {
  const target = navigation.get(link[locatorView]);
  if (!target)
    throw new Error("Cannot follow a link outside a task or welcome view");
  const { client, welcome } = target;
  const attribute = welcome ? "href" : "data-tid";
  const expected = welcome
    ? projectTaskHref(
        latestWorkspaces(client),
        client.tasks.get(tid),
        String(tid),
      )
    : String(tid);
  if (expected === undefined)
    throw new Error(`Cannot find workspace project for task ${tid}`);
  await link[navigationIdentity](attribute, expected);
  return taskView(client, tid);
}
