import { ConversationOutline } from "../components/ConversationOutline";
import { conversationOutline, wholeTaskOutline } from "../conversationOutline";
import type { TaskState } from "../types";
import { createDraftImageUploads } from "../draftImageUploads";
import { TaskStore } from "../taskStore";
import { taskUuid } from "../taskProjections";
import { TaskStoreContext, useTidProjection } from "../useTaskStore";
import renderToString from "preact-render-to-string";
import { OverlayProvider } from "../overlay";
import { DevModeContext } from "../devMode";
import {
  buildProjectHref,
  taskPath,
  type TaskHref,
  withQuestionEvent,
  type TaskRouteFields,
} from "../routing";
import type { QuestionEventRef } from "../generated/protocol";
import { existingTaskSettings } from "../existingTaskSettings";
import {
  locatorView,
  navigationIdentity,
  ProbeView,
  type ProbeLocator,
} from "./locator";
import type { HarnessClient } from "./client";

type RenderClient = Pick<
  HarnessClient,
  "agentUsage" | "connected" | "draftStore" | "devMode" | "tasks"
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
const [
  { SessionView },
  { Sidebar },
  { AgentUsageContext, SidebarAccountUsage },
  { TaskRoutesContext },
  { WelcomePage },
] = await Promise.all([
  import("../components/SessionView"),
  import("../components/Sidebar"),
  import("../components/SidebarAccountUsage"),
  import("../components/TaskLink"),
  import("../components/WelcomePage"),
]);

const unexpectedInteraction = () => {
  throw new Error("The render probe cannot invoke browser event handlers");
};

function getTaskHref(id: string) {
  if (id.length === 0)
    throw new Error("Expected a task ID in the render probe route");
  return taskPath(null, null, id);
}

function taskMarkup(
  client: RenderClient,
  tid: number,
  catalog?: readonly import("../protocol").AgentInfoEntry[],
  openSettings = false,
  typeInfo?: import("../useSessionManager").TypeInfo,
) {
  const { connected, devMode, draftStore, tasks } = client;
  if (devMode === undefined)
    throw new Error("Cannot render before server_status sets devMode");
  const tasksByUuid = new Map(
    Array.from(tasks.values(), (task) => [task.uuid, task]),
  );
  const store = new TaskStore();
  store.publish(
    Array.from(tasksByUuid, ([uuid, task]) => {
      const draft = draftStore.read(uuid);
      return [
        uuid,
        {
          ...task,
          ordinaryDraftPresent: draft === undefined ? undefined : draft !== "",
        },
      ];
    }),
    "always",
  );
  return renderToString(
    <OverlayProvider>
      <DevModeContext.Provider value={devMode}>
        <TaskStoreContext.Provider value={store}>
          <TaskRoutesContext.Provider
            value={{
              getTaskHref,
              getTaskEventHref: (
                id: string,
                _task: TaskRouteFields | undefined,
                event: QuestionEventRef,
              ) => withQuestionEvent(getTaskHref(id), event),
              taskTypes: [],
              taskTypesFor: () => [],
            }}
          >
            <div class="app has-sidebar">
              {sidebarMarkup(String(tid), client)}
              <div data-tid={tid} style={{ display: "contents" }}>
                <HeadlessSession
                  tid={tid}
                  connected={connected}
                  draftStore={draftStore}
                  task={tasks.get(tid)!}
                  catalog={catalog}
                  openSettings={openSettings}
                  typeInfo={typeInfo}
                />
              </div>
            </div>
          </TaskRoutesContext.Provider>
        </TaskStoreContext.Provider>
      </DevModeContext.Provider>
    </OverlayProvider>,
  );
}

function HeadlessSession({
  tid,
  connected,
  draftStore,
  task,
  catalog,
  openSettings,
  typeInfo,
}: {
  tid: number;
  connected: RenderClient["connected"];
  draftStore: RenderClient["draftStore"];
  task: TaskState;
  catalog?: readonly import("../protocol").AgentInfoEntry[];
  openSettings: boolean;
  typeInfo?: import("../useSessionManager").TypeInfo;
}) {
  const uuid = useTidProjection(tid, taskUuid);
  if (!uuid) throw new Error(`Cannot render missing task ${tid}`);
  // app.tsx:547–585 mounts the selected ordinary task pane. Only event
  // handlers are stubbed, including Archive, whose presence is meaningful.
  // The task list is loaded and dark theme is fixed for this probe.
  const heicConversion = { available: false };
  const agent = catalog?.find(
    ({ name }) => name === (task.agentName || task.sessionInfo?.agent_name),
  );
  return (
    <SessionView
      uuid={uuid}
      initiallyOpenSettings={catalog !== undefined}
      settingsAgent={agent}
      agentDisplayName={agent?.display_name ?? agent?.driver}
      settingsAgents={openSettings ? catalog : undefined}
      settingsAllowedAgents={typeInfo?.allowed_agents}
      settingsRetainedAgents={typeInfo?.retained_agents}
      settings={
        openSettings && agent
          ? {
              edit: existingTaskSettings(
                task.overrides ?? {},
                agent.name,
                task.taskType ?? "",
              ),
            }
          : undefined
      }
      onExistingAgentChange={openSettings ? unexpectedInteraction : undefined}
      onExistingOverridesChange={
        openSettings ? unexpectedInteraction : undefined
      }
      connectionStatus={connected ? "connected" : "disconnected"}
      tasksLoading={false}
      isActive
      onSend={unexpectedInteraction}
      onInterrupt={unexpectedInteraction}
      onKill={unexpectedInteraction}
      onCheckConditionWait={unexpectedInteraction}
      onCloseStdin={unexpectedInteraction}
      onResume={unexpectedInteraction}
      onPromote={unexpectedInteraction}
      onFork={unexpectedInteraction}
      onUndo={unexpectedInteraction}
      onUnsend={unexpectedInteraction}
      onSendNow={unexpectedInteraction}
      onBackgroundToolCall={unexpectedInteraction}
      onApproveRetry={unexpectedInteraction}
      onUndoConfirm={unexpectedInteraction}
      onUndoDismiss={unexpectedInteraction}
      ordinaryDraftStore={draftStore}
      draftImageUploads={createDraftImageUploads(unexpectedInteraction)}
      onSaveDraft={unexpectedInteraction}
      theme="dark"
      onToggleTheme={unexpectedInteraction}
      onToggleSidebar={unexpectedInteraction}
      onSetArchived={unexpectedInteraction}
      onSetPaused={unexpectedInteraction}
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
}

function sidebarMarkup(
  activeTaskId: string | null,
  client: Pick<HarnessClient, "tasks" | "draftStore" | "agentUsage">,
) {
  // The headless cell has one workspace and project, so it uses the full
  // sidebar index.
  return (
    <AgentUsageContext.Provider value={client.agentUsage}>
      <Sidebar
        readInputDraft={(tid) => readInputDraft(client, tid)}
        tasksLoading={false}
        activeTaskId={activeTaskId}
        automaticSelection={false}
        drawerOpen={false}
        onSelectTask={unexpectedInteraction}
        onNewTask={unexpectedInteraction}
        newTaskHref="/"
        showBackButton
        onBack={unexpectedInteraction}
        backHref="/"
        getTaskHref={getTaskHref}
        onOpenSearch={unexpectedInteraction}
        onArchive={unexpectedInteraction}
        accountUsage={<SidebarAccountUsage activeTaskId={activeTaskId} />}
      />
    </AgentUsageContext.Provider>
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
  task: TaskRouteFields | undefined,
  tid: string,
) {
  const workspace = workspaces.find(({ name }) => name === task?.workspace);
  const project = workspace?.projects.find(
    ({ path }) => path === task?.projectPath,
  );
  return workspace && project
    ? taskPath(workspace.name, project.name, tid)
    : undefined;
}

function readInputDraft(
  client: Pick<HarnessClient, "tasks" | "draftStore">,
  tid: number,
) {
  const task = client.tasks.get(tid)!;
  return client.draftStore.read(task.uuid) ?? task.serverDraft ?? "";
}

function welcomeMarkup(
  client: Pick<HarnessClient, "frames" | "tasks" | "draftStore">,
) {
  const workspaces = latestWorkspaces(client);
  const tasksByUuid = new Map(
    Array.from(client.tasks.values(), (task) => [task.uuid, task]),
  );
  const store = new TaskStore();
  store.publish(
    Array.from(tasksByUuid, ([uuid, task]) => {
      const draft = client.draftStore.read(uuid);
      return [
        uuid,
        {
          ...task,
          ordinaryDraftPresent: draft === undefined ? undefined : draft !== "",
        },
      ];
    }),
    "always",
  );
  const welcomeTaskHref: TaskHref = (id, task) =>
    projectTaskHref(workspaces, task, id) ?? getTaskHref(id);
  return renderToString(
    <TaskStoreContext.Provider value={store}>
      <TaskRoutesContext.Provider
        value={{
          getTaskHref: welcomeTaskHref,
          taskTypes: [],
          taskTypesFor: () => [],
        }}
      >
        <OverlayProvider>
          <div class="app welcome-page-container">
            <WelcomePage
              readInputDraft={(tid) => readInputDraft(client, tid)}
              workspaces={workspaces}
              tasksLoaded
              onNavigateToProject={unexpectedInteraction}
              getProjectHref={buildProjectHref}
              getTaskHref={welcomeTaskHref}
              notices={{}}
              onRefreshWorkspaces={unexpectedInteraction}
              scanState="idle"
            />
          </div>
        </OverlayProvider>
      </TaskRoutesContext.Provider>
    </TaskStoreContext.Provider>,
  );
}

const navigation = new WeakMap<
  ProbeView,
  { client: HarnessClient; welcome: boolean }
>();

export async function taskView(
  client: HarnessClient,
  tid: number,
  options?: { openInfo?: boolean; openSettings?: boolean },
) {
  await client.waitFor(
    `task ${tid} details`,
    () => client.tasks.get(tid)?.detailsLoaded,
  );
  return taskViewWithDetails(client, tid, options);
}

export function taskViewWithDetails(
  client: HarnessClient,
  tid: number,
  { openInfo = false, openSettings = false } = {},
) {
  if (!client.tasks.get(tid)?.detailsLoaded)
    throw new Error(`Cannot render task ${tid} before its details arrive`);
  const view = new ProbeView(
    client.waitFor.bind(client),
    () => {
      if (!openInfo && !openSettings) return taskMarkup(client, tid);
      const catalog = client.frames
        .filter((frame) => "type" in frame && frame.type === "agents_list")
        .at(-1);
      if (!catalog) throw new Error("Cannot render Info before agents_list");
      const task = client.tasks.get(tid);
      const projectTypes = client.frames
        .filter(
          (frame) =>
            "type" in frame && frame.type === "project_task_types_list",
        )
        .filter(
          (frame) =>
            frame.workspace === task?.workspace &&
            frame.project_path === task.projectPath,
        )
        .at(-1);
      return taskMarkup(
        client,
        tid,
        catalog.agents,
        openSettings,
        projectTypes?.type_info.find(({ name }) => name === task?.taskType),
      );
    },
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

// SessionView opens the overview through browser interaction. Render the
// overview directly from the same reduced conversation in this probe.
export function conversationOverviewView(client: HarnessClient, tid: number) {
  return new ProbeView(client.waitFor.bind(client), () =>
    renderToString(
      <ConversationOutline
        entries={wholeTaskOutline(
          client.tasks.get(tid)!.outlinePrefix,
          conversationOutline(client.tasks.get(tid)!),
        )}
        mobile={false}
        findEntryInView={() => undefined}
        onSelect={unexpectedInteraction}
        onClose={unexpectedInteraction}
      />,
    ),
  );
}

export async function messageListView(client: HarnessClient, tid: number) {
  await client.waitFor(
    `task ${tid} details`,
    () => client.tasks.get(tid)?.detailsLoaded,
  );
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
