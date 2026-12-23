import { taskListEntry } from "./testFixtures/controlMessages";
// @vitest-environment jsdom

import {
  deliverTaskList,
  tasksListFixture,
  taskUpdateFixture,
  type TaskSnapshotFixture,
} from "./test-support/taskSnapshots";
import { reduceTaskEvent } from "./taskFrames";
import { TaskStoreContext } from "./useTaskStore";
import { loadingView } from "./historyReplayReset";
import { deliverFixtureEvent } from "./testing/isolatedEventFixtures";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import { OverlayProvider } from "./overlay";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import { h, render } from "preact";
import renderToString from "preact-render-to-string";
import { SessionView } from "./components/SessionView";
import { act } from "preact/test-utils";
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from "vitest";
import { configureTreeSitterAssets } from "./lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "./test-support/treeSitterAssets";
import { createDraftImageUploads } from "./draftImageUploads";
import type { Connection } from "./connection";
import type { HistoryBoundary } from "./protocol";
import { patchHistoryEvent } from "./sessionReducer";
import { sidebarRow } from "./taskProjections";
import { deepFreeze } from "./testing/deepFreeze";
import { replayStream, type ReplayOperation } from "./testing/replayStreams";
import type { TaskState } from "./types";
import {
  getLiveTaskForTest,
  useTaskManager,
  type TaskManager,
} from "./useSessionManager";
import { WriteBatch } from "./writeBatch";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const tid = 42;
let path: string;
const route = vi.fn<(href: string, replace?: boolean) => void>();
const frames = new Map<number, FrameRequestCallback>();
const addToast = vi.fn();
let frameId = 0;
let root: Element;
let restoreDocumentHidden: () => void;
let manager: TaskManager;
let connection: InstanceType<typeof MockConnection>;

const browserDocument = vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
  return { hidden: false };
});

vi.mock("preact-iso", () => ({
  useLocation: () => ({ route, path }),
}));

vi.mock("./connection", () => ({
  Connection: function (
    ...[, , catalogBase]: ConstructorParameters<typeof Connection>
  ) {
    connection = new MockConnection(catalogBase);
    return connection;
  },
}));

// The hook assigns the callbacks when it connects.
const MockConnection = vi.hoisted(
  () =>
    class MockConnection {
      onTaskMessage!: NonNullable<Connection["onTaskMessage"]>;
      onUnconfirmedUserMessage!: NonNullable<
        Connection["onUnconfirmedUserMessage"]
      >;
      onControlMessage!: NonNullable<Connection["onControlMessage"]>;
      onStatusChange!: NonNullable<Connection["onStatusChange"]>;
      onSessionEnded!: NonNullable<Connection["onSessionEnded"]>;

      readonly requestTaskTypes = vi.fn<Connection["requestTaskTypes"]>();
      readonly writeComposer = vi.fn<Connection["writeComposer"]>(() => true);
      readonly recallOutboxItem = vi.fn<Connection["recallOutboxItem"]>(
        () => true,
      );
      readonly sendAgentDialogResponse =
        vi.fn<Connection["sendAgentDialogResponse"]>();
      readonly sendAskUserResponse = vi.fn<Connection["sendAskUserResponse"]>(
        () => true,
      );
      readonly sendPermissionPromptResponse = vi.fn<
        Connection["sendPermissionPromptResponse"]
      >(() => true);
      readonly unsendMessage = vi.fn<Connection["unsendMessage"]>(() => true);
      readonly sendNow = vi.fn<Connection["sendNow"]>(() => true);
      readonly undoTask = vi.fn<Connection["undoTask"]>();
      readonly resumeTask = vi.fn<Connection["resumeTask"]>(() => true);
      readonly requestHistory = vi.fn<Connection["requestHistory"]>(() => true);
      readonly unsubscribeHistory = vi.fn<Connection["unsubscribeHistory"]>(
        () => true,
      );

      offeredBase: ReturnType<
        NonNullable<ConstructorParameters<typeof Connection>[2]>
      >;

      constructor(
        private readonly catalogBase: ConstructorParameters<
          typeof Connection
        >[2],
      ) {}

      connect() {
        this.offeredBase = this.catalogBase?.();
        this.onStatusChange("connected");
      }

      disconnect() {
        this.onStatusChange("disconnected");
      }
    },
);

function Probe() {
  manager = useTaskManager(addToast);
  return null;
}

async function mountColdManager() {
  await act(() => {
    render(null, root);
  });
  await act(() => {
    render(h(Probe, {}), root);
  });
}

type ReplayEvent = Extract<ReplayOperation, { kind: "event" }>;

function deliver({ event, seq, ts, refs }: ReplayEvent) {
  deliverFixtureEvent(connection.onTaskMessage, tid, event, seq, ts, refs);
}

function deliverEventPatch(
  boundary: HistoryBoundary | null,
  base: number | null,
  seq: number,
  ambiguous = false,
) {
  deliverFixtureEvent(
    connection.onTaskMessage,
    tid,
    {
      type: "cydo/event_patch",
      boundary,
      native_uuid_ambiguous: ambiguous,
    },
    seq,
    undefined,
    { base },
  );
}

function reduceEvent(task: TaskState, { event, seq, ts, refs }: ReplayEvent) {
  return reduceTaskEvent(task, event, seq, ts, refs);
}

function currentTask() {
  return manager.getByTid(tid)!;
}

async function flush(deliverMessages: () => void) {
  await act(() => {
    deliverMessages();
    expect(frames.size).toBe(1);
    const [id, callback] = frames.entries().next().value!;
    frames.delete(id);
    callback(0);
  });
  manager.store.forEachTask((task) => deepFreeze(task));
}

function listedTask(
  driver: TaskSnapshotFixture["driver"] = "claude",
  draft?: string,
): TaskSnapshotFixture {
  return {
    action_refusals: testTaskActionRefusals,
    tid,
    driver,
    runtime_driver: driver,
    draft,
    child_count: 0,
    browse_only: false,
    alive: true,
    resumable: false,
    input_state: "ready",
    agent_bound: false,
    isProcessing: true,
    status: "active",
  };
}

function publishTaskList(
  driver?: TaskSnapshotFixture["driver"],
  draft?: string,
) {
  return flush(() => {
    connection.onControlMessage({ type: "workspaces_list", workspaces: [] });
    deliverTaskList(
      connection.onControlMessage,
      [listedTask(driver, draft)],
      true,
    );
  });
}

function publishServerStatus(initialEvents: number) {
  return flush(() => {
    connection.onControlMessage({
      type: "server_status",
      protocol_fingerprint: PROTOCOL_FINGERPRINT,
      dev_mode: false,
      build_id: "",
      ui: {
        config_editor: {
          enabled: false,
          config_path: "/config/config.yaml",
          workspace: "",
          project_path: "",
          files: [],
        },
        performance: {
          rendered_tasks: {
            target: 4,
            unrender_after_ms: 300_000,
            idle_delay_ms: 2_000,
          },
        },
        history: { initial_events: initialEvents },
        usage: { coloring: "pace", remaining: false },
        sidebar: { order: "oldest_first", sort: "creation" },
      },
      heic_conversion: { available: true },
      auth_enabled: false,
    });
  });
}

describe("task event batches", () => {
  beforeEach(async () => {
    route.mockReset();
    path = "/source/project";
    vi.stubGlobal("location", { pathname: path });
    vi.stubGlobal("CSS", { supports: () => false });
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        observe() {}
        disconnect() {}
      },
    );
    vi.stubGlobal("matchMedia", () => ({
      matches: true,
      addEventListener() {},
      removeEventListener() {},
    }));
    const documentHidden = vi
      .spyOn(document, "hidden", "get")
      .mockImplementation(() => browserDocument.hidden);
    restoreDocumentHidden = () => {
      documentHidden.mockRestore();
    };
    const session = new Map<string, string>();
    const local = new Map<string, string>();
    vi.stubGlobal("localStorage", {
      getItem: (key: string) => local.get(key) ?? null,
      setItem: (key: string, value: string) => local.set(key, value),
    });
    vi.stubGlobal("sessionStorage", {
      getItem: (key: string) => session.get(key) ?? null,
      setItem: (key: string, value: string) => session.set(key, value),
      removeItem: (key: string) => session.delete(key),
    });
    vi.stubGlobal("requestAnimationFrame", (callback: FrameRequestCallback) => {
      frames.set(++frameId, callback);
      return frameId;
    });
    vi.stubGlobal("cancelAnimationFrame", (id: number) => frames.delete(id));
    root = document.createElement("div");
    document.body.appendChild(root);

    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishTaskList();
    expect(currentTask()).toBeDefined();
  });

  afterEach(async () => {
    await act(() => {
      render(null, root);
    });
    root.remove();
    frames.clear();
    restoreDocumentHidden();
    vi.unstubAllGlobals();
  });

  it.each(["completion", "disconnect"] as const)(
    "publishes the first catalog packet immediately and batches later packets until %s",
    async (end) => {
      await mountColdManager();
      const { store } = manager;
      const sidebar = vi.fn(() =>
        [...store.index("sidebar").values()].map((row) => row.tid),
      );
      const byTid = vi.fn(() => store.getByTid(tid + 1));
      const stopSidebar = store.subscribeIndex("sidebar")(sidebar);
      const stopTid = store.subscribeTid(tid + 1)(byTid);
      const sendPacket = (tids: number[], complete = false) =>
        flush(() => {
          connection.onControlMessage(
            tasksListFixture(
              tids.map((tid) => ({ ...listedTask(), tid })),
              complete,
            ),
          );
        });

      try {
        await sendPacket([tid]);
        expect(sidebar).toHaveBeenCalledOnce();
        expect(sidebar).toHaveReturnedWith([tid]);

        await sendPacket([tid + 1]);
        expect(byTid).toHaveBeenCalledOnce();
        expect(byTid).toHaveReturnedWith(
          expect.objectContaining({ tid: tid + 1 }),
        );
        await sendPacket([tid + 2]);
        expect(sidebar).toHaveBeenCalledOnce();

        if (end === "completion") {
          await sendPacket([], true);
          expect(sidebar).toHaveNthReturnedWith(2, [tid, tid + 1, tid + 2]);
        } else {
          await act(() => {
            connection.onStatusChange("disconnected");
          });
          expect(sidebar).toHaveNthReturnedWith(2, []);
          await act(() => {
            connection.onStatusChange("connected");
          });
          await sendPacket([], true);
        }
        expect(sidebar).toHaveBeenCalledTimes(2);
      } finally {
        stopSidebar();
        stopTid();
      }
    },
  );

  it.each(["complete", "disconnect"] as const)(
    "releases held sidebar notifications for retained rows at %s",
    async (end) => {
      await mountColdManager();
      await flush(() => {
        connection.onControlMessage(tasksListFixture([listedTask()], true));
      });
      const row = currentTask();
      await act(() => {
        connection.onStatusChange("disconnected");
        connection.onStatusChange("connected");
      });
      expect(currentTask()).toBe(row);

      const sidebar = vi.fn(() =>
        [...manager.store.index("sidebar").values()].map(({ tid }) => tid),
      );
      const stop = manager.store.subscribeIndex("sidebar")(sidebar);
      try {
        await flush(() => {
          connection.onControlMessage(tasksListFixture([listedTask()], false));
        });
        expect(currentTask()).toBe(row);
        await flush(() => {
          deliverTaskList(
            connection.onControlMessage,
            [{ ...listedTask(), tid: tid + 1 }],
            false,
          );
        });
        expect(sidebar).not.toHaveBeenCalled();
        if (end === "complete")
          await flush(() => {
            deliverTaskList(connection.onControlMessage, []);
          });
        else
          await act(() => {
            connection.onStatusChange("disconnected");
          });
        expect(sidebar).toHaveBeenCalledExactlyOnceWith();
        expect(sidebar).toHaveReturnedWith([tid, tid + 1]);
      } finally {
        stop();
      }
    },
  );

  it.each([undefined, "server draft"] as const)(
    "reuses a catalog-only row on empty resume with draft %s",
    async (draft) => {
      await mountColdManager();
      const checkpoint = tasksListFixture([listedTask("claude", draft)], true);
      await flush(() => {
        connection.onControlMessage(checkpoint);
      });
      const row = currentTask();
      await act(() => {
        connection.onStatusChange("disconnected");
        connection.onStatusChange("connected");
        connection.onStatusChange("disconnected");
        connection.onStatusChange("connected");
      });
      await flush(() => {
        connection.onControlMessage({
          type: "tasks_resume",
          catalog_epoch: checkpoint.catalog_epoch!,
          base_rev: checkpoint.catalog_rev!,
          catalog_rev: checkpoint.catalog_rev!,
          draft_images_seq: checkpoint.draft_images_seq,
          tasks: [],
          deleted: [],
        });
      });
      expect(currentTask()).toBe(row);
      await act(() => {
        manager.ordinaryDraftStore.edit(row.uuid, draft ?? "");
      });
      expect(manager.readComposerForTest?.(tid)).toMatchObject({
        local: draft ?? "",
      });
    },
  );

  it.each(["catalog", "unrelated"] as const)(
    "requires a full catalog after a buffered %s handler fails",
    async (failure) => {
      const dropped = taskUpdateFixture({ ...listedTask(), title: "Dropped" });
      const later = { ...listedTask(), tid: tid + 1, title: "Later revision" };
      const stale = { ...listedTask(), tid: tid + 2 };
      await flush(() => {
        connection.onControlMessage(taskUpdateFixture(stale));
      });

      await expect(
        flush(() => {
          if (failure === "catalog") {
            connection.onControlMessage(tasksListFixture([listedTask()], true));
          } else {
            deliverEventPatch(null, null, 0);
          }
          connection.onControlMessage({ ...dropped, catalog_rev: 2 });
        }),
      ).rejects.toThrow(
        failure === "catalog"
          ? "Tasks list arrived after completion"
          : "Boundary patch requires a base",
      );
      await flush(() => {
        connection.onControlMessage({
          ...taskUpdateFixture(later),
          catalog_rev: 3,
        });
      });
      expect(currentTask().title).toBeUndefined();
      expect(manager.getByTid(later.tid)?.title).toBe(later.title);

      await act(() => {
        connection.disconnect();
        connection.connect();
      });
      expect(connection.offeredBase).toBeUndefined();
      await flush(() => {
        connection.onControlMessage({
          ...tasksListFixture(
            [{ ...listedTask(), title: "Dropped" }, later],
            true,
          ),
          catalog_rev: 3,
        });
      });
      expect(currentTask().title).toBe("Dropped");
      expect(manager.getByTid(later.tid)?.title).toBe(later.title);
      expect(manager.getByTid(stale.tid)).toBeUndefined();
      await act(() => {
        connection.disconnect();
        connection.connect();
      });
      expect(connection.offeredBase).toEqual({ epoch: "test", rev: 3 });
    },
  );

  it("recovers offline text and retires a deleted composer on the resume cut", async () => {
    await mountColdManager();
    const deleted = tid + 1;
    const checkpoint = tasksListFixture(
      [listedTask(), { ...listedTask(), tid: deleted, draft: "Removed draft" }],
      true,
    );
    await flush(() => {
      connection.onControlMessage(checkpoint);
    });
    const uuid = currentTask().uuid;
    await act(() => {
      connection.onStatusChange("disconnected");
      manager.ordinaryDraftStore.edit(uuid, "Typed while offline");
      connection.onStatusChange("connected");
    });
    await flush(() => {
      connection.onControlMessage({ type: "workspaces_list", workspaces: [] });
    });
    expect(manager.readComposerForTest?.(deleted)?.local).toBe("Removed draft");
    await flush(() => {
      connection.onControlMessage({
        type: "tasks_resume",
        catalog_epoch: checkpoint.catalog_epoch!,
        base_rev: checkpoint.catalog_rev!,
        catalog_rev: checkpoint.catalog_rev! + 1,
        draft_images_seq: checkpoint.draft_images_seq,
        tasks: [],
        deleted: [deleted],
      });
    });
    expect(manager.getByTid(deleted)).toBeUndefined();
    expect(manager.readComposerForTest?.(deleted)).toBeUndefined();
    expect(manager.readComposerForTest?.(tid)).toMatchObject({
      local: "Typed while offline",
    });
  });

  it("clears retained rows and buffered work when the session ends", async () => {
    await act(() => {
      connection.onStatusChange("disconnected");
      connection.onStatusChange("connected");
      connection.onControlMessage(tasksListFixture([listedTask()], false));
      connection.onSessionEnded();
    });
    expect(manager.signedOut).toBe(true);
    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.store.index("sidebar").size).toBe(0);
    expect(frames.size).toBe(0);
  });

  it("reports a correlated Resume error and waits for server task state", async () => {
    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture(
          taskListEntry({
            tid,
            child_count: 0,
            browse_only: false,
            alive: false,
            resumable: true,
            agent_bound: true,
            isProcessing: false,
            status: "waiting",
          }),
        ),
      );
    });
    const task = currentTask();
    await act(() => {
      manager.resume(task.uuid);
    });
    expect(connection.resumeTask).toHaveBeenCalledExactlyOnceWith(
      tid,
      expect.any(String) as unknown,
    );
    expect(currentTask()).toBe(task);
    const correlation_id = connection.resumeTask.mock.calls[0]![1];
    await act(() => {
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id,
        error: "Agent startup failed",
      });
    });
    expect(manager.serverError).toEqual({
      tid,
      message: "Agent startup failed",
    });
    expect(currentTask()).toBe(task);

    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture(
          taskListEntry({
            tid,
            child_count: 0,
            browse_only: false,
            alive: true,
            resumable: false,
            input_state: "ready",
            agent_bound: true,
            isProcessing: false,
            status: "alive",
          }),
        ),
      );
    });
    expect(currentTask()).toMatchObject({
      alive: true,
      resumable: false,
      status: "alive",
    });
  });

  it("uses the global icon catalog until the task's project catalog arrives", async () => {
    const project = { workspace: "source", projectPath: "/other" };
    const globalTypes = [
      { name: "plan", icon: "plan", allowed_agents: ["agent"] },
    ];
    const projectTypes = [
      ...globalTypes,
      { name: "flaky_investigator", icon: "bug", allowed_agents: ["agent"] },
    ];

    await flush(() => {
      connection.onControlMessage({
        type: "task_types_list",
        workspace: "",
        project_path: "",
        entry_points: [],
        type_info: globalTypes,
        default_task_type: "",
      });
    });

    expect(manager.taskTypesFor(project)).toEqual(globalTypes);

    await flush(() => {
      connection.onControlMessage({
        type: "project_task_types_list",
        workspace: project.workspace,
        project_path: project.projectPath,
        entry_points: [],
        type_info: projectTypes,
      });
    });

    expect(manager.taskTypesFor(project)).toEqual(projectTypes);
    expect(manager.taskTypesFor({ ...project, workspace: "another" })).toEqual(
      globalTypes,
    );
  });

  describe("sidebar projection", () => {
    beforeEach(async () => {
      await flush(() => {
        connection.onControlMessage({
          type: "workspaces_list",
          workspaces: [
            {
              name: "source",
              projects: [
                { name: "project", path, virtual: false, exists: true },
              ],
              default_agent: "",
              default_task_type: "",
              discovery: "ready",
            },
          ],
        });
      });
    });

    const updateActivity = (last_active: number) =>
      flush(() => {
        connection.onControlMessage(
          taskUpdateFixture({
            action_refusals: testTaskActionRefusals,
            tid,
            child_count: 0,
            browse_only: false,
            alive: true,
            resumable: false,
            input_state: "ready" as const,
            agent_bound: false,
            isProcessing: true,
            status: "active",
            workspace: "source",
            project_path: path,
            last_active,
          }),
        );
      });

    const setSort = (sort: "creation" | "activity") =>
      flush(() => {
        connection.onControlMessage({
          type: "server_status",
          protocol_fingerprint: PROTOCOL_FINGERPRINT,
          dev_mode: false,
          build_id: "",
          ui: {
            config_editor: {
              enabled: false,
              config_path: "/config/config.yaml",
              workspace: "",
              project_path: "",
              files: [],
            },
            performance: {
              rendered_tasks: {
                target: 4,
                unrender_after_ms: 300_000,
                idle_delay_ms: 2_000,
              },
            },
            history: { initial_events: 1000 },
            usage: { coloring: "pace", remaining: false },
            sidebar: { order: "oldest_first", sort },
          },
          heic_conversion: { available: false },
          auth_enabled: false,
        });
      });

    it.each(["creation", "activity"] as const)(
      "tracks activity in the sidebar index with %s sorting",
      async (sort) => {
        await updateActivity(100);
        await setSort(sort);
        const before = manager.store.index("sidebar");
        expect([...before.values()]).toMatchObject([{ tid, lastActive: 100 }]);

        await updateActivity(200);
        const after = manager.store.index("sidebar");
        expect(after).not.toBe(before);
        expect([...after.values()]).toMatchObject([{ tid, lastActive: 200 }]);
      },
    );
  });

  it("keeps a newer AskUserQuestion pending when a stale response is sent", async () => {
    const prompt = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "first",
      questions: [],
      draft: { answers: [], comment: "" },
    };
    await flush(() => {
      connection.onControlMessage(prompt);
      connection.onControlMessage({ ...prompt, tool_use_id: "second" });
    });
    const current = currentTask();
    expect(current.pendingAskUser?.toolUseId).toBe("second");

    const answer = JSON.stringify({ error: "Dismissed" });
    await act(() => {
      manager.sendAskUserResponse(tid, "first", answer, vi.fn());
    });

    expect(connection.sendAskUserResponse).toHaveBeenCalledExactlyOnceWith(
      tid,
      "first",
      answer,
      expect.any(String) as unknown,
    );
    expect(currentTask()).toBe(current);
  });

  describe.each([
    { kind: "question", error: "Question is no longer active" },
    { kind: "permission", error: "Permission prompt is no longer active" },
  ] as const)("$kind answer settlement", ({ kind, error }) => {
    const toolUseId = "pending-tool";
    const content =
      kind === "question"
        ? JSON.stringify({ error: "Dismissed" })
        : JSON.stringify({ behavior: "allow" });
    let before: TaskState;

    beforeEach(async () => {
      await flush(() => {
        connection.onControlMessage(
          kind === "question"
            ? {
                type: "ask_user_question",
                tid,
                tool_use_id: toolUseId,
                questions: [],
                draft: { answers: [], comment: "" },
              }
            : {
                type: "permission_prompt",
                tid,
                tool_use_id: toolUseId,
                tool_name: "Bash",
                name: "Bash",
                input: { command: "echo test" },
                allow_for_session: false,
                deny_reason: true,
                draft: { reasonOpen: false, reason: "" },
              },
        );
      });
      before = currentTask();
      expect(
        (kind === "question" ? before.pendingAskUser : before.pendingPermission)
          ?.toolUseId,
      ).toBe(toolUseId);
    });

    function sender() {
      return kind === "question"
        ? connection.sendAskUserResponse
        : connection.sendPermissionPromptResponse;
    }

    function submit(onSettled: () => void) {
      const send =
        kind === "question"
          ? manager.sendAskUserResponse
          : manager.sendPermissionPromptResponse;
      send(tid, toolUseId, content, onSettled);
      const call = sender().mock.lastCall!;
      expect(call).toEqual([tid, toolUseId, content, expect.any(String)]);
      return call[3];
    }

    function receive(correlation_id: string, reason?: string) {
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id,
        ...(reason === undefined ? {} : { error: reason }),
      });
    }

    it.each(["success", "error"] as const)(
      "leaves task state to the server and settles on %s",
      async (result) => {
        const onSettled = vi.fn();
        let id!: string;
        await act(() => {
          id = submit(onSettled);
        });
        expect(currentTask()).toBe(before);
        expect(onSettled).not.toHaveBeenCalled();

        await act(() => {
          receive(id, result === "error" ? error : undefined);
        });
        expect(onSettled).toHaveBeenCalledOnce();
        expect(manager.serverError).toEqual(
          result === "error" ? { tid, message: error } : null,
        );
        expect(currentTask()).toBe(before);
        if (result === "success") {
          await flush(() => {
            connection.onControlMessage({
              type:
                kind === "question" ? "ask_user_question" : "permission_prompt",
              tid,
              tool_use_id: null,
            });
          });
          const task = currentTask();
          expect(
            kind === "question" ? task.pendingAskUser : task.pendingPermission,
          ).toBeNull();
          expect(task.isProcessing).toBe(before.isProcessing);
        }
      },
    );

    it("settles only outstanding answers on disconnect", async () => {
      const replied = vi.fn();
      const outstanding = vi.fn();
      await act(() => {
        const id = submit(replied);
        submit(outstanding);
        receive(id);
      });
      expect(replied).toHaveBeenCalledOnce();
      expect(outstanding).not.toHaveBeenCalled();

      await act(() => {
        connection.onStatusChange("disconnected");
      });
      expect(outstanding).toHaveBeenCalledOnce();
      expect(replied).toHaveBeenCalledOnce();
    });

    it("settles synchronously and drops ownership when sending fails", async () => {
      sender().mockReturnValueOnce(false);
      const onSettled = vi.fn();
      let id!: string;
      await act(() => {
        id = submit(onSettled);
        expect(onSettled).toHaveBeenCalledOnce();
      });
      expect(() => {
        receive(id);
      }).toThrow("Unknown task write result");
    });
  });

  it("waits for server status before requesting history with the configured budget", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory).not.toHaveBeenCalled();

    await publishServerStatus(50);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      50,
      0,
    );
  });

  it("publishes once for 200 events and matches sequential reduction", async () => {
    const events: ReplayEvent[] = [];
    for (const operation of replayStream("claude", 42)) {
      if (operation.kind === "event") events.push(operation);
      if (events.length === 200) break;
    }
    const expected = events.reduce(reduceEvent, currentTask());
    const before = manager.store.version;
    await flush(() => {
      events.forEach(deliver);
    });

    expect(currentTask()).toEqual(expected);
    expect(manager.store.version - before).toBe(1);
  });

  it("applies later events, boundary replacements and acks after freezing each publication", async () => {
    const user = {
      kind: "event",
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: "history-user",
        content: [{ type: "text", text: "History prompt" }],
        history_boundary: { kind: "user", anchor: "original-anchor" },
      },
      seq: 1,
      ts: 1_700_000_000_001,
      refs: { base: null },
    } satisfies ReplayEvent;
    const nextUser = {
      ...user,
      event: { ...user.event, item_id: "next-user" },
      seq: 2,
      ts: user.ts + 1,
    } satisfies ReplayEvent;
    const nonce = "pending-user";
    await flush(() => {
      deliver(user);
      connection.onUnconfirmedUserMessage(
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: nonce,
          content: [{ type: "text", text: "Pending prompt" }],
        },
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    const before = currentTask();
    expect(before.messages).toContainEqual(
      expect.objectContaining({ nonce, ackState: 2 }),
    );

    const replacement = {
      ...user.event,
      history_boundary: { kind: "user", anchor: "new-anchor" },
    } as const;
    const deferred = {
      ...nextUser.event,
      history_boundary: { kind: "user", anchor: "next-anchor" },
    } as const;
    await flush(() => {
      deliver(nextUser);
      deliverEventPatch(replacement.history_boundary, user.seq, 3);
      deliverEventPatch(deferred.history_boundary, nextUser.seq, 4);
    });

    const updated = patchHistoryEvent(
      reduceEvent(before, nextUser),
      replacement,
      user.seq,
    );
    expect(currentTask()).toEqual(
      patchHistoryEvent(updated, deferred, nextUser.seq),
    );
    expect(currentTask().messages).toContainEqual(
      expect.objectContaining({ nonce, ackState: 2 }),
    );
  });

  it("withdraws a published prompt boundary through the connection", async () => {
    const user = {
      kind: "event",
      event: {
        type: "item/started",
        item_type: "user_message",
        item_id: "legacy-prompt",
        content: [{ type: "text", text: "Legacy prompt" }],
      },
      seq: 1,
      ts: 1_700_000_000_001,
      refs: { base: null },
    } satisfies ReplayEvent;
    const publication = {
      ...user.event,
      history_boundary: { kind: "user", anchor: "shared" },
    } as const;

    await flush(() => {
      deliver(user);
      deliverEventPatch(publication.history_boundary, user.seq, 2);
    });
    expect(currentTask().replacementEvents.get(user.seq)).toEqual(publication);
    await flush(() => {
      deliverEventPatch(null, user.seq, 3, true);
    });
    expect(currentTask().replacementEvents.get(user.seq)).toEqual({
      ...user.event,
      native_uuid_ambiguous: true,
    });
    expect(currentTask().messages).toHaveLength(1);
  });

  it("keeps a task deleted after an event in the same flush", async () => {
    const { uuid } = currentTask();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "before-control",
          content: [{ type: "text", text: "Before control message" }],
        },
        undefined,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "task_deleted",
        catalog_rev: 1,
        tid,
      });
    });

    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.store.getTask(uuid)).toBeUndefined();
  });

  it("keeps events on both sides of a title update in the same flush", async () => {
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "before-control",
          content: [{ type: "text", text: "Before control message" }],
        },
        undefined,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "title_update",
        tid,
        title: "Renamed",
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "user_message",
          item_id: "after-title",
          content: [{ type: "text", text: "After rename" }],
        },
        undefined,
        undefined,
        { base: null },
      );
    });

    expect(currentTask()).toMatchObject({
      title: "Renamed",
      messages: [
        {
          type: "user",
          content: [{ type: "text", text: "Before control message" }],
        },
        { type: "user", content: [{ type: "text", text: "After rename" }] },
      ],
    });
  });

  const replayEvents: ReplayEvent[] = [];
  for (const operation of replayStream("claude", 42)) {
    if (operation.kind === "event") replayEvents.push(operation);
    if (replayEvents.length === 100) break;
  }

  async function requestInitialHistory(initialEvents?: number) {
    const previousPath = path;
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    if (initialEvents !== undefined) await publishServerStatus(initialEvents);
    path = previousPath;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["replace"]);
  }

  function startHistory(total = replayEvents.length, generation = 1) {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total,
      window_start: 0,
      history_length: total,
      user_before_window: false,
      epoch: "test-epoch",
      generation,
    });
  }

  function endHistory() {
    connection.onControlMessage({ type: "task_history_end", tid });
  }

  it.each([
    "title update",
    "session init",
    "history graft",
    "task reload",
    "turn result",
    "process exit",
  ] as const)(
    "matches a cold catalog after empty resume following %s",
    async (change) => {
      const pending = change === "title update";
      const replay = change === "session init" || change === "history graft";
      const canonical = {
        ...listedTask("claude", pending ? "Pending draft text" : undefined),
        agent_name: "configured-agent",
        ...(pending && {
          status: "pending" as const,
          alive: false,
          isProcessing: false,
        }),
      };
      const focused = { ...listedTask(), tid: tid + 1 };
      const baseline = tasksListFixture(
        [{ ...canonical, title: pending ? "Old title" : undefined }, focused],
        true,
      );
      if (replay) {
        path = `/source/project/task/${tid}`;
        vi.stubGlobal("location", { pathname: path });
      }
      await mountColdManager();
      if (replay) await publishServerStatus(3);
      await flush(() => {
        connection.onControlMessage(
          replay ? { ...baseline, history_tid: tid } : baseline,
        );
      });

      if (pending) {
        await flush(() => {
          connection.onControlMessage({ type: "title_update", tid, title: "" });
        });
      } else if (replay) {
        await act(() => {
          manager.retainHistory(new Set([tid]));
        });
        await flush(() => {
          startHistory(2);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            {
              type: "session/init",
              session_id: "recorded-session",
              model: "claude",
              cwd: "/source/project",
              tools: [],
              agent_version: "1.0.0",
              permission_mode: "default",
              agent: "claude",
              agent_name: "recorded-agent",
            },
            0,
          );
          deliverHistoryUser("retained history", 1);
          if (change === "history graft") endHistory();
        });
        expect(currentTask().historyLoaded).toBe(change === "history graft");
        if (change === "history graft") {
          // A catalog row can refresh the configuration after history loads.
          await flush(() => {
            connection.onControlMessage(taskUpdateFixture(canonical));
          });
        }
      } else {
        await flush(() => {
          if (change === "task reload") {
            connection.onControlMessage({
              type: "task_reload",
              tid,
              reason: "history_lineage",
            });
          } else if (change === "turn result") {
            connection.onTaskMessage(
              tid,
              {
                type: "turn/result",
                subtype: "success",
                is_error: false,
                num_turns: 1,
                duration_ms: 1,
                usage: { input_tokens: 1, output_tokens: 1 },
              },
              undefined,
              undefined,
              { rowBase: null },
            );
          } else {
            connection.onTaskMessage(tid, { type: "process/exit", code: 0 });
          }
        });
      }

      path = `/source/project/task/${focused.tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        connection.disconnect();
        connection.connect();
        render(h(Probe, {}), root);
      });
      const base = connection.offeredBase!;
      expect(base).toEqual({
        epoch: baseline.catalog_epoch,
        rev: change === "history graft" ? 1 : baseline.catalog_rev,
      });
      await publishServerStatus(3);
      await flush(() => {
        connection.onControlMessage({
          type: "tasks_resume",
          catalog_epoch: base.epoch,
          base_rev: base.rev,
          catalog_rev: base.rev,
          draft_images_seq: baseline.draft_images_seq,
          tasks: [],
          deleted: [],
        });
      });
      if (change === "history graft") {
        await flush(() => {
          connection.onControlMessage({
            type: "task_history_resume",
            tid,
            outline: [],
            epoch: "test-epoch",
            generation: 1,
            from_length: 2,
            history_length: 2,
          });
          endHistory();
        });
        expect(currentTask().messages).toContainEqual(
          expect.objectContaining({ uuid: "retained history" }),
        );
      }
      const readCatalog = () => ({
        title: currentTask().title,
        agentName: currentTask().agentName,
        processing: currentTask().isProcessing,
        lifecycle: [
          currentTask().alive,
          currentTask().ending,
          currentTask().canKill,
          currentTask().needsAttention,
          currentTask().hasPendingQuestion,
        ],
        sidebar: sidebarRow(currentTask()),
      });
      const resumed = readCatalog();

      await mountColdManager();
      await flush(() => {
        connection.onControlMessage(
          tasksListFixture([canonical, focused], true),
        );
      });
      expect(resumed).toEqual(readCatalog());
    },
  );

  describe("with a held catalog packet", () => {
    const sidebar = vi.fn(() =>
      [...manager.store.index("sidebar").values()].map(({ tid }) => ({
        tid,
        title: manager.store.projectTid(tid, sidebarRow)?.title,
      })),
    );
    let stopSidebar: () => void;

    beforeEach(async () => {
      await mountColdManager();
      sidebar.mockClear();
      stopSidebar = manager.store.subscribeIndex("sidebar")(sidebar);
      await flush(() => {
        connection.onControlMessage({
          type: "workspaces_list",
          workspaces: [],
        });
        deliverTaskList(connection.onControlMessage, [listedTask()], false);
      });
      await flush(() => {
        connection.onControlMessage(
          tasksListFixture([{ ...listedTask(), tid: tid + 1 }], false),
        );
      });
      expect(sidebar).toHaveBeenCalledOnce();
      expect(sidebar).toHaveReturnedWith([expect.objectContaining({ tid })]);
    });

    afterEach(() => {
      stopSidebar();
    });

    it("publishes the held sidebar rows with the new title when the key stays equal", async () => {
      const before = manager.store.index("sidebar");
      await flush(() => {
        connection.onControlMessage({
          type: "title_update",
          tid: tid + 1,
          title: "Renamed during catalog delivery",
        });
      });

      expect(manager.store.index("sidebar")).toBe(before);
      expect(sidebar).toHaveBeenCalledTimes(2);
      expect(sidebar).toHaveNthReturnedWith(2, [
        expect.objectContaining({ tid }),
        { tid: tid + 1, title: "Renamed during catalog delivery" },
      ]);
    });

    it("keeps later rows held after a release and releases an empty final packet", async () => {
      await flush(() => {
        connection.onControlMessage({
          type: "title_update",
          tid: tid + 1,
          title: "Released row",
        });
      });
      const anotherTid = tid + 2;
      await flush(() => {
        connection.onControlMessage(
          tasksListFixture([{ ...listedTask(), tid: anotherTid }], false),
        );
      });
      expect(manager.getByTid(anotherTid)).toBeDefined();
      expect(sidebar).toHaveBeenCalledTimes(2);

      await flush(() => {
        connection.onControlMessage(tasksListFixture([], true));
      });
      expect(sidebar).toHaveBeenCalledTimes(3);
      expect(sidebar).toHaveNthReturnedWith(3, [
        expect.objectContaining({ tid }),
        expect.objectContaining({ tid: tid + 1 }),
        expect.objectContaining({ tid: anotherTid }),
      ]);
    });

    it("keeps the sidebar notification held through a history reply and live output", async () => {
      const before = manager.store.index("sidebar");
      await requestInitialHistory(3);
      await flush(() => {
        startHistory(1);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "item/started",
            item_type: "text",
            item_id: "assistant",
            text: "Replayed",
          },
          0,
          undefined,
          { rowBase: 0 },
        );
        endHistory();
      });
      expect(currentTask().historyLoaded).toBe(true);
      expect(manager.store.index("sidebar")).toBe(before);
      expect(sidebar).toHaveBeenCalledOnce();

      await flush(() => {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "item/delta",
            delta_type: "text_delta",
            item_id: "assistant",
            content: " and streamed",
          },
          1,
          undefined,
          { base: 0 },
        );
      });
      const task = currentTask();
      expect(task.blocks.get(task.itemIdMap.get("assistant")!)).toMatchObject({
        text: "Replayed and streamed",
      });
      expect(manager.store.index("sidebar")).toBe(before);
      expect(sidebar).toHaveBeenCalledOnce();
    });

    it.each([
      ["edit", 2],
      ["history_lineage", 1],
      ["history_unavailable", 1],
    ] as const)(
      "handles reload reason %s with an unchanged sidebar key and %i sidebar notifications in total",
      async (reason, notifications) => {
        await requestInitialHistory(3);
        await flush(() => {
          startHistory(0);
          endHistory();
        });
        expect(currentTask().historyLoaded).toBe(true);
        expect(sidebar).toHaveBeenCalledOnce();
        const before = manager.store.index("sidebar");

        await flush(() => {
          connection.onControlMessage({ type: "task_reload", tid, reason });
        });

        expect(currentTask().historyLoaded).toBe(false);
        expect(manager.store.index("sidebar")).toBe(before);
        expect(sidebar).toHaveBeenCalledTimes(notifications);
      },
    );
  });

  it("ignores deleted history replies while the next selected task loads", async () => {
    const survivorTid = tid + 1;
    const user = {
      type: "item/started",
      item_type: "user_message",
      item_id: "replayed-user",
      uuid: "replayed-user",
      content: [{ type: "text", text: "Replayed user prompt" }],
    } satisfies ReplayEvent["event"];
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "exit" });
    });
    expect(connection.requestHistory.mock.calls.map(([id]) => id)).toEqual([
      tid,
      tid,
    ]);
    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture({
          action_refusals: testTaskActionRefusals,
          tid: survivorTid,
          child_count: 0,
          browse_only: false,
          alive: true,
          resumable: false,
          input_state: "ready" as const,
          agent_bound: false,
          isProcessing: false,
          status: "active",
        }),
      );
      startHistory(1);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_deleted",
        catalog_rev: 1,
        tid,
      });
    });

    path = `/source/project/task/${survivorTid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory.mock.lastCall?.[0]).toBe(survivorTid);
    const survivor = manager.getByTid(survivorTid);
    expect(survivor?.historyRequests).toEqual(["replace"]);
    await flush(() => {
      deliverFixtureEvent(connection.onTaskMessage, tid, user, 0, undefined, {
        base: null,
      });
      endHistory();
      connection.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Task history is unavailable",
      });
    });
    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.getByTid(survivorTid)).toEqual(survivor);
    expect(manager.serverError).toBeNull();

    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid: survivorTid,
        total: 1,
        window_start: 0,
        history_length: 1,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        survivorTid,
        user,
        0,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "task_history_end",
        tid: survivorTid,
      });
    });
    expect(manager.getByTid(survivorTid)).toMatchObject({
      historyLoaded: true,
      messages: [{ uuid: user.uuid }],
    });
  });

  const historyUser = (uuid: string) =>
    ({
      type: "item/started",
      item_type: "user_message",
      item_id: uuid,
      uuid,
      content: [{ type: "text", text: uuid }],
    }) satisfies ReplayEvent["event"];

  function startWindow(windowStart: number, total: number, historyLength = 12) {
    connection.onControlMessage({
      type: "task_history_start",
      outline: [],
      tid,
      total,
      window_start: windowStart,
      history_length: historyLength,
      user_before_window: windowStart > 0,
      epoch: "test-epoch",
      generation: 1,
    });
  }

  async function publishWindow(historyLength = 12) {
    await flush(() => {
      startWindow(9, 1, historyLength);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
  }

  function deliverHistoryUser(uuid: string, seq: number) {
    deliverFixtureEvent(
      connection.onTaskMessage,
      tid,
      historyUser(uuid),
      seq,
      undefined,
      { base: null },
    );
  }

  async function loadRetainedHistory() {
    await act(() => {
      manager.retainHistory(new Set([tid]));
    });
    await requestInitialHistory(3);
    await publishWindow(10);
  }

  it("applies catalog and draft controls while dropping late user receipts until the resume header", async () => {
    await loadRetainedHistory();
    const checkpoint = currentTask().historyCheckpoint;
    await act(() => {
      manager.retainHistory(new Set());
    });
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["resume"]);
    const receipt = () => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("queued while detached"),
        "detached-receipt",
        undefined,
        false,
        10,
        "detached-receipt",
        null,
      );
    };
    await flush(() => {
      receipt();
      connection.onControlMessage({
        type: "title_update",
        tid,
        title: "title from peer",
      });
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "set",
        text: "draft from peer",
      });
    });
    expect(currentTask().title).toBe("title from peer");
    expect(currentTask().serverDraft).toBe("draft from peer");
    expect(currentTask().historyCheckpoint).toEqual(checkpoint);
    expect(currentTask().messages.map(({ uuid }) => uuid)).toEqual(["recent"]);

    await flush(() => {
      connection.onControlMessage({
        type: "task_history_resume",
        tid,
        outline: [],
        epoch: "test-epoch",
        generation: 1,
        from_length: 10,
        history_length: 11,
      });
      receipt();
      endHistory();
    });
    expect(currentTask().historyCheckpoint?.length).toBe(11);
    expect(currentTask().messages.at(-1)?.nonce).toBe("detached-receipt");
  });

  it.each([false, true])(
    "restores the undone prompt after the user leaves during Undo (detached=%s)",
    async (detached) => {
      await act(() => {
        manager.retainHistory(new Set([tid]));
      });
      await requestInitialHistory(3);
      const projectPath = path;
      const taskPath = `${projectPath}/task/${tid}`;
      path = taskPath;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
      await flush(() => {
        startHistory(2);
        deliverHistoryUser("keep this turn", 0);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            ...historyUser("my undone prompt"),
            history_boundary: { kind: "user", anchor: "my undone prompt" },
          },
          1,
          undefined,
          { base: null },
        );
        endHistory();
      });
      await act(() => {
        manager.undoPreview(tid, "my undone prompt");
      });
      const requestId = connection.undoTask.mock.lastCall?.at(-1) as string;
      expect(requestId).toBeTruthy();
      await flush(() => {
        connection.onControlMessage({
          type: "undo_preview",
          tid,
          correlation_id: requestId,
          count_unit: "history_entries",
          messages_removed: 1,
          can_revert_files: false,
          scope: "scope-before-undo",
        });
      });
      await act(() => {
        manager.undoConfirm(tid, true, false);
      });
      path = projectPath;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
        manager.undoDismiss(tid);
        if (detached) manager.retainHistory(new Set());
      });
      expect(currentTask().undoPending?.kind).toBe("applying");
      expect(connection.undoTask).toHaveBeenCalledTimes(2);
      expect(connection.unsubscribeHistory).toHaveBeenCalledTimes(
        detached ? 1 : 0,
      );

      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "undo",
          undo_anchor: "my undone prompt",
        });
        connection.onControlMessage({
          type: "undo_result",
          tid,
          correlation_id: connection.undoTask.mock.lastCall?.at(-1) as string,
          output: "",
        });
      });
      path = taskPath;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        manager.retainHistory(new Set([tid]));
        render(h(Probe, {}), root);
      });
      await flush(() => {
        startHistory(1, 2);
        deliverHistoryUser("keep this turn", 0);
        endHistory();
      });

      expect(currentTask().messages.map(({ uuid }) => uuid)).toEqual([
        "keep this turn",
      ]);
      expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe(
        "my undone prompt",
      );
    },
  );

  it("accepts undo of a live row missed while detached", async () => {
    await act(() => {
      manager.retainHistory(new Set([tid]));
    });
    await requestInitialHistory(3);
    await flush(() => {
      startHistory(1);
      deliverHistoryUser("retained prefix", 0);
      endHistory();
    });
    await act(() => {
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "undo",
        undo_anchor: "from-missed-turn",
      });
    });
    expect(currentTask().historyCheckpoint).toBeUndefined();
    expect(currentTask().preReloadDrafts).toBeUndefined();
  });

  it("does not restore an older window row when the undone row is newer than the detached cut", async () => {
    await loadRetainedHistory();
    await act(() => {
      manager.retainHistory(new Set());
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "undo",
        undo_anchor: "from-missed-turn",
      });
    });
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["replace"]);
    await publishWindow(10);
    expect(currentTask().messages.map(({ uuid }) => uuid)).toEqual(["recent"]);
    expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe("");
  });

  it("holds a detached send until its reply and seal both settle", async () => {
    await loadRetainedHistory();
    await act(() => {
      manager.retainHistory(new Set());
    });
    const checkpoint = currentTask().historyCheckpoint;
    connection.requestHistory.mockClear();
    await act(() => {
      expect(manager.send(currentTask().uuid, "sent after detach")).toBe(true);
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledTimes(1);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      3,
      0,
      checkpoint,
    );
    const seal = connection.writeComposer.mock.lastCall![0];
    if (seal.type !== "seal_draft")
      throw new Error("Send did not seal the draft");
    const correlation_id = seal.correlation_id;
    await act(() => {
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "seal",
        text: "",
        correlation_id,
        outbox: [
          { id: seal.item_id, text: seal.text, images: [], state: "queued" },
        ],
      });
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id,
      });
    });
    expect(currentTask().pendingSeals).toHaveLength(0);
    expect(connection.unsubscribeHistory).toHaveBeenCalledTimes(1);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_resume",
        tid,
        outline: [],
        epoch: "test-epoch",
        generation: 1,
        from_length: 10,
        history_length: 11,
      });
      deliverHistoryUser("sent after detach", 10);
      endHistory();
    });
    expect(currentTask().messages.map(({ uuid }) => uuid)).toEqual([
      "recent",
      "sent after detach",
    ]);
    expect(connection.unsubscribeHistory).toHaveBeenCalledTimes(2);
  });

  it("ignores a stale reply after a deletion crossing a quick revisit", async () => {
    await loadRetainedHistory();
    await act(() => {
      manager.retainHistory(new Set());
    });
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["resume"]);
    await flush(() => {
      connection.onControlMessage({
        type: "task_deleted",
        tid,
        catalog_rev: 1,
      });
      connection.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Task history is unavailable",
      });
    });
    expect(manager.getByTid(tid)).toBeUndefined();
    expect(manager.serverError).toBeNull();
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
  });

  it.each(["paused", "importable"] as const)(
    "revisits a detached %s task with the right replay kind",
    async (kind) => {
      const importing = kind === "importable";
      await flush(() => {
        connection.onControlMessage(
          taskUpdateFixture({
            ...listedTask(),
            alive: false,
            isProcessing: false,
            status: importing ? "importable" : "waiting",
            paused: !importing,
          }),
        );
      });
      await loadRetainedHistory();
      const checkpoint = currentTask().historyCheckpoint;
      expect(Boolean(checkpoint)).toBe(!importing);
      await act(() => {
        manager.retainHistory(new Set());
      });
      expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(
        tid,
      );
      connection.requestHistory.mockClear();
      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        manager.retainHistory(new Set([tid]));
        render(h(Probe, {}), root);
      });
      const calls = connection.requestHistory.mock.calls;
      expect(calls).toHaveLength(1);
      expect(calls[0]!.slice(4)).toEqual(importing ? [] : [checkpoint]);
      await publishWindow(10);
      expect(currentTask().historyLoaded).toBe(true);
      expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(
        tid,
      );
    },
  );

  it("flushes before detaching and resumes from the applied checkpoint", async () => {
    await loadRetainedHistory();
    await act(() => {
      deliverHistoryUser("buffered", 10);
      expect(currentTask().historyCheckpoint?.length).toBe(10);
      connection.unsubscribeHistory.mockImplementation(() => {
        expect(currentTask().historyCheckpoint?.length).toBe(11);
        return true;
      });
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);

    const checkpoint = currentTask().historyCheckpoint;
    const prefix = currentTask().messages;
    await act(() => {
      deliverHistoryUser("missed", 11);
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("stale echo"),
        "stale echo",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    });
    expect(frames.size).toBe(0);
    expect(currentTask().messages).toEqual(prefix);
    expect(currentTask().historyCheckpoint).toEqual(checkpoint);

    connection.requestHistory.mockClear();
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory.mock.calls).toEqual([
      [tid, "", 3, 0, checkpoint],
    ]);
    await act(() => {
      deliverHistoryUser("still in flight from the old subscription", 11);
    });
    expect(frames.size).toBe(0);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_resume",
        tid,
        outline: [],
        epoch: "test-epoch",
        generation: 1,
        from_length: 11,
        history_length: 12,
      });
      deliverHistoryUser("missed", 11);
      endHistory();
    });
    expect(currentTask().messages).toMatchObject([
      ...prefix,
      { uuid: "missed" },
    ]);
    expect(currentTask().historyCheckpoint?.length).toBe(12);
  });

  it("detaches a task only after its unretained history request settles", async () => {
    await act(() => {
      manager.retainHistory(new Set([tid]));
    });
    await requestInitialHistory(3);
    await flush(() => {
      startHistory(1);
    });
    await act(() => {
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();
    await flush(() => {
      deliverHistoryUser("last replay row", 0);
      endHistory();
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
    expect(currentTask().historyCheckpoint?.length).toBe(1);
  });

  it("keeps the task selected by a focus hint as its history reply ends", async () => {
    await act(() => {
      manager.retainHistory(new Set());
    });
    await requestInitialHistory(3);
    route.mockImplementation((href) => {
      vi.stubGlobal("location", { pathname: href });
    });
    await flush(() => {
      startHistory(1);
      deliverHistoryUser("newly selected", 0);
      connection.onControlMessage({
        type: "focus_hint",
        from_tid: 0,
        to_tid: tid,
      });
      endHistory();
    });
    expect(manager.getActiveTaskId()).toBe(String(tid));
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();
  });

  it.each(["cancelled", "refused"] as const)(
    "holds an unretained task until un-send is %s",
    async (result) => {
      await loadRetainedHistory();
      await act(() => {
        manager.unsendMessage(tid, "recent");
        manager.retainHistory(new Set());
      });
      expect(connection.unsendMessage).toHaveBeenCalledExactlyOnceWith(
        tid,
        "recent",
      );
      expect(connection.unsubscribeHistory).not.toHaveBeenCalled();

      await flush(() => {
        if (result === "refused") {
          connection.onControlMessage({
            type: "error",
            tid,
            operation: "unsend_message",
            correlation_id: "recent",
            message: "The message was already delivered",
          });
        } else {
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            {
              type: "user_message/consumed",
              uuid: "recent",
              consumed_as: "cancelled",
              correlation_id: "recent",
            },
            10,
            undefined,
            { base: 9 },
          );
        }
      });
      expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe(
        result === "cancelled" ? "recent" : "",
      );
      expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(
        tid,
      );
    },
  );

  it("keeps an unretained task subscribed until a pending seal settles", async () => {
    await loadRetainedHistory();
    await act(() => {
      expect(manager.send(currentTask().uuid, "pending seal")).toBe(true);
    });
    expect(currentTask().pendingSeals).toHaveLength(1);
    const write = connection.writeComposer.mock.lastCall?.[0];
    expect(write?.type).toBe("seal_draft");
    await act(() => {
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();

    await act(() => {
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id: write!.correlation_id!,
        error: "fixture rejected seal",
      });
    });
    expect(currentTask().pendingSeals).toHaveLength(0);
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
  });

  it("does not eagerly restore a detached task after reconnect", async () => {
    await loadRetainedHistory();
    await act(() => {
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
    connection.requestHistory.mockClear();

    await act(() => {
      connection.disconnect();
    });
    await act(() => {
      connection.connect();
    });
    await publishTaskList();
    await publishServerStatus(3);
    expect(connection.requestHistory).not.toHaveBeenCalled();
    expect(currentTask().historyCheckpoint).toBeUndefined();

    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      3,
      0,
    );
  });

  it("detaches an eager resume after reconnect when its pane is no longer retained", async () => {
    await loadRetainedHistory();
    const checkpoint = currentTask().historyCheckpoint;
    connection.requestHistory.mockClear();
    await act(() => {
      connection.disconnect();
      // The pane cache has no entries after the task store is cleared.
      manager.retainHistory(new Set());
    });
    await act(() => {
      connection.connect();
    });
    await publishServerStatus(3);
    await publishTaskList();
    expect(connection.requestHistory.mock.calls).toEqual([
      [tid, "", 3, 0, checkpoint],
    ]);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_resume",
        tid,
        outline: [],
        epoch: "test-epoch",
        generation: 1,
        from_length: 10,
        history_length: 10,
      });
    });
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();
    await flush(endHistory);
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);
    expect(currentTask().historyCheckpoint).toEqual(checkpoint);
  });

  it("requests a full replay when a retained inactive task reloads before activation", async () => {
    await loadRetainedHistory();
    connection.requestHistory.mockClear();
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
    });
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();
    expect(connection.requestHistory).not.toHaveBeenCalled();
    expect(currentTask().historyCheckpoint).toBeUndefined();

    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      3,
      0,
    );
    await publishWindow(10);
    expect(currentTask().historyLoaded).toBe(true);
    expect(connection.unsubscribeHistory).not.toHaveBeenCalled();
  });

  it("keeps an omitted live acknowledgement out of the window after replaying history", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("visible-receipt"),
        "receipt-in-window",
        undefined,
        true,
        10,
        undefined,
        null,
      );
    });
    expect(currentTask().messages.at(-1)).toMatchObject({
      ackState: 2,
      nonce: "receipt-in-window",
    });
    const before = currentTask().messages;
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("omitted-event"),
        7,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages).toEqual(before);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("omitted-receipt"),
        "receipt-under-window",
        undefined,
        true,
        8,
        undefined,
        null,
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("after-omitted-receipt"),
        11,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages.slice(0, -1)).toEqual(before);
    expect(currentTask().messages.at(-1)?.uuid).toBe("after-omitted-receipt");
  });

  it("creates a stored row from a new server receipt", async () => {
    await requestInitialHistory(3);
    await publishWindow(10);
    const nonce = "server-receipt";
    expect(currentTask().messages.map((row) => row.uuid)).toEqual(["recent"]);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("receipt"),
        nonce,
        undefined,
        false,
        10,
        nonce,
        null,
      );
    });
    expect(currentTask().messages).toMatchObject([
      { uuid: "recent" },
      { nonce, originSeq: 10, ackState: 3 },
    ]);
  });

  it("recalls a queued item through the server and adopts the returned composer", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const item = {
      id: "queued-item",
      text: "Original prompt",
      images: [],
      state: "queued",
    } as const;
    await flush(() => {
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "seal",
        text: "Follow-up",
        outbox: [{ ...item, images: [] }],
      });
    });
    expect(currentTask().outbox.map(({ id }) => id)).toEqual([item.id]);

    await act(() => {
      manager.recallOutboxItem(tid, item.id);
    });
    expect(connection.recallOutboxItem).toHaveBeenCalledExactlyOnceWith({
      type: "recall_outbox_item",
      tid,
      item_id: item.id,
      correlation_id: expect.any(String) as unknown,
    });
    const request = connection.recallOutboxItem.mock.lastCall![0];
    await flush(() => {
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 2,
        op: "recall",
        prefix: item.text,
        text: "Original prompt\n\nFollow-up",
        outbox: [],
        correlation_id: request.correlation_id,
      });
    });
    expect(currentTask().outbox).toEqual([]);
    expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe(
      "Original prompt\n\nFollow-up",
    );
    expect(connection.writeComposer).not.toHaveBeenCalled();
  });

  it("reports an already-sent recall without changing the composer", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const draft = manager.ordinaryDraftStore.read(currentTask().uuid);
    await act(() => {
      manager.recallOutboxItem(tid, "sent-item");
    });
    const request = connection.recallOutboxItem.mock.lastCall![0];
    await act(() => {
      connection.onControlMessage({
        type: "task_write_result",
        tid,
        correlation_id: request.correlation_id,
        error: "already_sent",
      });
    });
    expect(addToast).toHaveBeenCalledWith(
      "info",
      "The message was already sent.",
    );
    expect(manager.ordinaryDraftStore.read(currentTask().uuid)).toBe(draft);
    expect(connection.writeComposer).not.toHaveBeenCalled();
  });

  describe("Send now", () => {
    const nonce = "native-queued-item";
    const pendingKey = `${tid}:${nonce}`;

    async function sendNow() {
      await act(() => {
        manager.sendNow(tid, nonce);
      });
      return connection.sendNow.mock.calls[0]![2];
    }

    beforeEach(() => {
      addToast.mockClear();
    });

    it("sends the queued item ID and tracks it as pending", async () => {
      const correlation = await sendNow();
      expect(correlation).toMatch(
        /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i,
      );
      expect(connection.sendNow).toHaveBeenCalledExactlyOnceWith(
        tid,
        nonce,
        correlation,
      );
      expect(manager.pendingSendNow).toEqual(new Set([pendingKey]));
    });

    it.each([
      { label: "success", notice: undefined },
      { label: "a notice", notice: "The message is already being delivered." },
    ])("clears pending on $label", async ({ notice }) => {
      const correlation_id = await sendNow();
      expect(manager.pendingSendNow.has(pendingKey)).toBe(true);
      await act(() => {
        connection.onControlMessage({
          type: "task_write_result",
          tid,
          correlation_id,
          ...(notice === undefined ? {} : { notice }),
        });
      });
      expect(manager.pendingSendNow.has(pendingKey)).toBe(false);
      if (notice === undefined) expect(addToast).not.toHaveBeenCalled();
      else expect(addToast).toHaveBeenCalledExactlyOnceWith("info", notice);
      expect(manager.serverError).toBeNull();
    });

    it("reports the server error and clears pending", async () => {
      const correlation_id = await sendNow();
      const error = "Send now failed: control request failed";
      await act(() => {
        connection.onControlMessage({
          type: "task_write_result",
          tid,
          correlation_id,
          error,
        });
      });
      expect(manager.serverError).toEqual({ tid, message: error });
      expect(manager.pendingSendNow.has(pendingKey)).toBe(false);
      expect(addToast).not.toHaveBeenCalled();
    });

    it("clears pending on disconnect", async () => {
      await sendNow();
      expect(manager.pendingSendNow.has(pendingKey)).toBe(true);
      await act(() => {
        connection.disconnect();
      });
      expect(manager.pendingSendNow.size).toBe(0);
    });

    it("rejects a reply with an unknown correlation while Send now is pending", async () => {
      await sendNow();
      expect(() => {
        connection.onControlMessage({
          type: "task_write_result",
          tid,
          correlation_id: "unknown-correlation",
        });
      }).toThrow("Unknown task write result: unknown-correlation");
      expect(manager.pendingSendNow.has(pendingKey)).toBe(true);
    });
  });

  it("counts a persisted agent-acked envelope during initial replay", async () => {
    await requestInitialHistory(3);
    await flush(() => {
      startWindow(9, 3);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("persisted"),
        9,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().historyReceived).toBe(1);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("acked"),
        "acked-nonce",
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    expect(currentTask().historyReceived).toBe(2);
    await flush(endHistory);
    expect(currentTask().messages.at(-1)).toMatchObject({ ackState: 2 });
  });

  it("requests twice the visible history span, then requests the entire history", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 6, 9);

    await flush(() => {
      startWindow(6, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);
  });

  it("publishes ordinary draft presence while keeping partial expansion history hidden", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const { uuid, messages } = currentTask();
    const drafts = manager.ordinaryDraftStore;
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });

    const hasOrdinaryDraft = () =>
      manager.store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft;
    expect(hasOrdinaryDraft()).toBe(false);
    for (const [draft, present] of [
      ["Draft during history expansion", true],
      ["", false],
    ] as const) {
      await act(() => {
        drafts.edit(uuid, draft);
      });
      expect(hasOrdinaryDraft()).toBe(present);
      expect(currentTask()).toMatchObject({
        historyRequests: ["expand"],
        historyReceived: 1,
      });
      expect(currentTask().messages).toBe(messages);
    }

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask().messages.map((message) => message.uuid)).toEqual([
      "earlier",
      "recent",
    ]);
    expect(hasOrdinaryDraft()).toBe(false);
  });

  it("publishes the peer composer update during expansion", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const { uuid, messages } = currentTask();
    expect(manager.ordinaryDraftStore.read(uuid)).toBe("");
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 2);
    });
    const present = () =>
      manager.store.projectTid(tid, sidebarRow)?.hasOrdinaryDraft;
    expect(present()).toBe(false);
    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture({
          action_refusals: testTaskActionRefusals,
          tid,
          child_count: 0,
          alive: true,
          resumable: false,
          browse_only: false,
          input_state: "ready" as const,
          agent_bound: false,
          isProcessing: false,
          status: "active",
          draft: "server fallback",
        }),
      );
      connection.onControlMessage({
        type: "draft_updated",
        tid,
        rev: 1,
        op: "set",
        text: "server fallback",
      });
    });
    expect(currentTask().messages).toBe(messages);
    expect(manager.ordinaryDraftStore.read(uuid)).toBe("server fallback");
    expect(present()).toBe(true);
    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture({
          action_refusals: testTaskActionRefusals,
          tid,
          child_count: 0,
          alive: false,
          resumable: false,
          browse_only: false,
          agent_bound: false,
          isProcessing: false,
          status: "pending",
          draft: "server fallback",
        }),
      );
    });
    expect(currentTask().messages).toBe(messages);
    expect(present()).toBe(false);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });
    expect(currentTask().messages).toBe(messages);
    expect(present()).toBe(true);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask().publishedReplay).toBeUndefined();
    expect(present()).toBe(true);
  });

  it("publishes expansion progress while keeping the old messages until replay ends", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    const oldMessages = currentTask().messages;
    await act(() => {
      manager.loadMoreHistory(tid);
    });

    const expectProgress = (received: number) => {
      expect
        .soft(currentTask(), `after ${received} replayed events`)
        .toMatchObject({
          historyLoaded: true,
          historyRequests: ["expand"],
          historyTotal: 2,
          historyReceived: received,
          messages: oldMessages,
        });
    };

    await flush(() => {
      startWindow(6, 2);
    });
    expectProgress(0);
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        6,
        undefined,
        { base: null },
      );
    });
    expectProgress(1);
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("queued"),
        "queued",
        undefined,
        undefined,
        undefined,
        undefined,
        null,
      );
    });
    expectProgress(2);
    const operations = { fork: { user: "jsonl" as const }, undo: {} };
    await flush(() => {
      connection.onControlMessage({
        type: "history_operations",
        tid,
        history_operations: operations,
      });
    });
    expectProgress(2);

    await flush(endHistory);
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyRequests: [],
      historyReceived: undefined,
      historyTotal: undefined,
      historyOperations: operations,
      messages: [{ uuid: "earlier" }, { nonce: "queued", ackState: 3 }],
    });
  });

  it("reuses the expanded budget on reload and waits for fresh status on reconnect", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    await flush(() => {
      startWindow(6, 1);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    connection.requestHistory.mockClear();
    await flush(() => {
      connection.onControlMessage({ type: "task_reload", tid, reason: "edit" });
    });
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      6,
      0,
    );

    connection.requestHistory.mockClear();
    await act(() => {
      connection.disconnect();
    });
    await act(() => {
      connection.connect();
    });
    await publishTaskList();
    expect(connection.requestHistory).not.toHaveBeenCalled();

    await publishServerStatus(4);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      4,
      0,
    );
  });

  it("applies an inactive reload bundle before the next subscribed live delta", async () => {
    await requestInitialHistory(3);
    await publishWindow();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("not-persisted"), pending: true },
        12,
      );
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);

    await flush(() => {
      startWindow(0, 2, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        0,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/started",
          item_type: "text",
          item_id: "subscribed-assistant",
          text: "Before",
        },
        1,
        undefined,
        { rowBase: 1 },
      );
      endHistory();
    });
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        {
          type: "item/delta",
          delta_type: "text_delta",
          item_id: "subscribed-assistant",
          content: " and after",
        },
        2,
        undefined,
        { base: 1 },
      );
    });
    const task = currentTask();
    expect(task).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 0,
      recoveredDrafts: [],
      recoveredDraftSeq: 1,
    });
    expect(
      task.blocks.get(task.itemIdMap.get("subscribed-assistant")!),
    ).toMatchObject({
      text: "Before and after",
    });
  });

  it("stops showing progress when an empty detached revisit fails", async () => {
    await act(() => {
      manager.retainHistory(new Set([tid]));
    });
    await requestInitialHistory(3);
    await flush(() => {
      startHistory(0);
      endHistory();
    });
    await act(() => {
      manager.retainHistory(new Set());
    });
    expect(connection.unsubscribeHistory).toHaveBeenCalledExactlyOnceWith(tid);

    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      manager.retainHistory(new Set([tid]));
      render(h(Probe, {}), root);
    });
    expect(currentTask().historyRequests).toEqual(["resume"]);
    expect(renderSession()).toContain("Loading session…");

    await flush(() => {
      connection.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "History unavailable",
      });
    });
    expect(currentTask()).toMatchObject({
      historyRequests: [],
      historyLoaded: false,
      messages: [],
      outbox: [],
    });
    expect(renderSession()).not.toContain("Loading session…");
  });

  it("renders an import preview after a rejected preview on the same socket", async () => {
    async function route(workspace: string) {
      path = `/${workspace}/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }
    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture({
          action_refusals: testTaskActionRefusals,
          tid,
          child_count: 0,
          browse_only: false,
          alive: false,
          isProcessing: false,
          resumable: true,
          agent_bound: true,
          status: "importable",
          import_workspaces: ["local"],
        }),
      );
    });
    await route("other");
    await publishServerStatus(3);
    expect(renderSession()).toContain("Loading session…");
    const socket = connection;
    expect(socket.requestHistory).toHaveBeenLastCalledWith(tid, "other", 3, 0);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Incompatible preview workspace",
      });
    });
    expect(manager.serverError).toMatchObject({
      tid,
      message: "Incompatible preview workspace",
    });

    expect(currentTask().historyRequests).toEqual([]);
    expect(currentTask().historyLoaded).toBe(false);
    expect(renderSession()).not.toContain("Loading session…");

    await route("local");
    expect(connection).toBe(socket);
    expect(socket.requestHistory).toHaveBeenLastCalledWith(tid, "local", 3, 0);
    await flush(() => {
      startWindow(9, 1);
      deliverFixtureEvent(
        socket.onTaskMessage,
        tid,
        historyUser("valid preview"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 9,
      messages: [{ uuid: "valid preview" }],
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        message: "Unrelated error",
      });
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
    await flush(() => {
      socket.onControlMessage({
        type: "error",
        tid,
        operation: "request_history",
        message: "Preview no longer available",
      });
    });
    expect(manager.serverError?.message).toBe("Preview no longer available");
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 9,
      historyRequests: [],
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(currentTask().historyRequests).toEqual(["expand"]);
  });

  it("reopens an import preview with its widened span in another workspace", async () => {
    async function route(workspace: string) {
      path = `/${workspace}/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }

    await flush(() => {
      connection.onControlMessage(
        taskUpdateFixture({
          action_refusals: testTaskActionRefusals,
          tid,
          child_count: 0,
          browse_only: false,
          alive: false,
          isProcessing: false,
          resumable: true,
          agent_bound: true,
          status: "importable",
          import_workspaces: ["local"],
        }),
      );
    });
    await route("local");
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadMoreHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(
      tid,
      "local",
      6,
      9,
    );

    await flush(() => {
      startWindow(3, 2);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("earlier"),
        3,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        9,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLength: 12,
      historyWindowStart: 3,
      historyWindowRequest: 6,
    });

    await route("another");
    expect(connection.requestHistory).toHaveBeenLastCalledWith(
      tid,
      "another",
      9,
      0,
    );
  });

  it("reuses an unanswered Load all budget on reload and preserves the recovered draft", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("unpersisted"), pending: true },
        12,
      );
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    });
    expect(connection.requestHistory.mock.calls.slice(-2)).toEqual([
      [tid, "", 0, 0],
      [tid, "", 0, 0],
    ]);

    for (const [index, uuid] of ["recent", "newer replay"].entries()) {
      await flush(() => {
        startWindow(0, 1);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser(uuid),
          0,
          undefined,
          { base: null },
        );
        endHistory();
      });
      expect(currentTask()).toMatchObject({
        historyLoaded: true,
        historyWindowStart: 0,
        historyRequests: index === 0 ? ["replace"] : [],
        messages: [{ uuid }],
      });
      expect(manager.readInputDraft(tid)).toBe(
        index === 0 ? "" : "unpersisted",
      );
    }
  });

  it("hands both recovered drafts to the composer after two inactive replays", async () => {
    async function route(open: boolean) {
      path = open ? `/source/project/task/${tid}` : "/source/project";
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        render(h(Probe, {}), root);
      });
    }

    await route(true);
    await publishServerStatus(3);
    await publishWindow();
    const reload = () => {
      connection.onControlMessage({
        type: "task_reload",
        tid,
        reason: "continuation",
      });
    };
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("draft A"), pending: true },
        12,
      );
      reload();
      reload();
    });
    expect(connection.requestHistory).toHaveBeenCalledTimes(3);
    await route(false);
    await publishWindow();
    expect(currentTask().recoveredDrafts).toEqual([]);
    await publishWindow();
    expect(manager.readInputDraft(tid)).toBe("draft A");
    await route(true);

    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        { ...historyUser("draft B"), pending: true },
        12,
      );
      reload();
    });
    await route(false);
    await publishWindow();
    await route(true);
    expect(manager.activeTaskId).toBe(String(tid));
    expect(manager.readInputDraft(tid)).toBe("draft B\n\ndraft A");
    expect(currentTask().recoveredDrafts).toEqual([]);
  });

  it.each([
    "active Load more",
    "inactive Load more",
    "inactive Load all",
  ] as const)(
    "renders the expanded window after %s and reload",
    async (mode) => {
      async function route(open: boolean) {
        path = open ? `/source/project/task/${tid}` : "/source/project";
        vi.stubGlobal("location", { pathname: path });
        await act(() => {
          render(h(Probe, {}), root);
        });
      }

      async function reply(start: number) {
        await flush(() => {
          startWindow(start, 1);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            historyUser(`user-${start}`),
            start,
            undefined,
            { base: null },
          );
          endHistory();
        });
      }

      await route(true);
      await publishServerStatus(3);
      await reply(9);
      const all = mode === "inactive Load all";
      const inactive = mode !== "active Load more";
      await act(() => {
        if (all) manager.loadAllHistory(tid);
        else manager.loadMoreHistory(tid);
      });
      const expandedStart = all ? 0 : 3;
      await reply(expandedStart);

      if (inactive) await route(false);
      connection.requestHistory.mockClear();
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "edit",
        });
      });
      if (inactive) {
        expect(connection.requestHistory).not.toHaveBeenCalled();
        await route(true);
      }

      // Model the server snapping forward to the first eligible boundary.
      const budget = connection.requestHistory.mock.lastCall![2];
      const cut = budget === 0 ? 0 : 12 - budget;
      await reply([0, 3, 9].find((start) => start >= cut)!);
      expect(currentTask()).toMatchObject({
        historyLoaded: true,
        historyWindowStart: expandedStart,
        messages: [{ uuid: `user-${expandedStart}` }],
      });
    },
  );

  it("discards a partially received Load all bundle when reconnecting", async () => {
    path = `/source/project/task/${tid}`;
    vi.stubGlobal("location", { pathname: path });
    await act(() => {
      render(h(Probe, {}), root);
    });
    await publishServerStatus(3);
    await publishWindow();
    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      startWindow(0, 4);
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("partially-replayed"),
        0,
        undefined,
        { base: null },
      );
    });
    expect(currentTask()).toMatchObject({
      historyRequests: ["expand"],
      messages: [{ uuid: "recent" }],
    });

    connection.requestHistory.mockClear();
    await act(() => {
      connection.disconnect();
      connection.connect();
    });
    await publishTaskList();
    expect(connection.requestHistory).not.toHaveBeenCalled();
    await publishServerStatus(3);
    expect(connection.requestHistory).toHaveBeenCalledExactlyOnceWith(
      tid,
      "",
      3,
      0,
    );
    await publishWindow();
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyRequests: [],
      messages: [{ uuid: "recent" }],
    });
  });

  it("deduplicates a live event before Load all and retains the event immediately after it", async () => {
    await requestInitialHistory(2);
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 2,
        window_start: 1,
        history_length: 3,
        user_before_window: true,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("older"),
        1,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("recent"),
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });
    await act(() => {
      manager.loadAllHistory(tid);
    });
    expect(connection.requestHistory).toHaveBeenLastCalledWith(tid, "", 0, 0);
    await flush(() => {
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("live-before"),
        3,
        undefined,
        { base: null },
      );
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 4,
        window_start: 0,
        history_length: 4,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      for (const [seq, uuid] of [
        "first",
        "older",
        "recent",
        "live-before",
      ].entries()) {
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          historyUser(uuid),
          seq,
          undefined,
          { base: null },
        );
      }
      endHistory();
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        historyUser("live-after"),
        4,
        undefined,
        { base: null },
      );
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      historyWindowStart: 0,
      historyRequests: [],
      messages: ["first", "older", "recent", "live-before", "live-after"].map(
        (uuid) => ({ uuid }),
      ),
    });
  });

  it("discards a pre-window replacement before the next replay can reuse its sequence", async () => {
    await requestInitialHistory(3);
    const olderUser = {
      type: "item/started",
      item_type: "user_message",
      item_id: "older-user",
      uuid: "older-user",
      content: [{ type: "text", text: "Older prompt" }],
      history_boundary: { kind: "user", anchor: "older-user" },
    } satisfies ReplayEvent["event"];
    const laterUser = {
      ...olderUser,
      item_id: "later-user",
      uuid: "later-user",
      history_boundary: { kind: "user", anchor: "later-user" },
    } satisfies ReplayEvent["event"];

    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 1,
        window_start: 2,
        history_length: 3,
        user_before_window: true,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        laterUser,
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });

    const before = currentTask();
    await flush(() => {
      deliverEventPatch({ kind: "user", anchor: "stale-anchor" }, 1, 3);
    });
    expect(currentTask().messages).toBe(before.messages);
    expect(currentTask().historyCheckpoint?.length).toBe(4);

    await act(() => {
      manager.loadAllHistory(tid);
    });
    await flush(() => {
      connection.onControlMessage({
        type: "task_history_start",
        outline: [],
        tid,
        total: 2,
        window_start: 0,
        history_length: 3,
        user_before_window: false,
        epoch: "test-epoch",
        generation: 1,
      });
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        olderUser,
        1,
        undefined,
        { base: null },
      );
      deliverFixtureEvent(
        connection.onTaskMessage,
        tid,
        laterUser,
        2,
        undefined,
        { base: null },
      );
      endHistory();
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: true,
      messages: [{ uuid: "older-user" }, { uuid: "later-user" }],
    });
    expect(currentTask().replacementEvents.get(1)).toMatchObject({
      history_boundary: { anchor: "older-user" },
    });
  });

  function completedHistory(task: TaskState): TaskState {
    return {
      ...task,
      historyCheckpoint: task.pendingCheckpoint,
      pendingCheckpoint: undefined,
      historyReloadCycle: undefined,
      historyLoaded: true,
      everLoaded: true,
      historyTotal: undefined,
      historyReceived: undefined,
      preReloadDrafts: undefined,
      historyRequests: [],
      historyReplyStarted: false,
      recoveredDrafts: [],
      sessionStatus: task.isProcessing ? task.sessionStatus : null,
    };
  }

  it("preserves a live agent acknowledgement through a history replay", async () => {
    await requestInitialHistory(3);
    const nonce = "queued";
    const event = {
      type: "item/started",
      item_type: "user_message",
      item_id: nonce,
      content: [{ type: "text", text: "Queued prompt" }],
    } satisfies ReplayEvent["event"];
    await flush(() => {
      connection.onUnconfirmedUserMessage(
        tid,
        event,
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });

    await flush(() => {
      startHistory();
      connection.onUnconfirmedUserMessage(
        tid,
        event,
        nonce,
        undefined,
        true,
        undefined,
        undefined,
        null,
      );
      endHistory();
    });
    expect(currentTask().messages.at(-1)).toMatchObject({ nonce, ackState: 2 });
  });

  it("publishes the loading view and reuses the first progress snapshot until replay ends", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    expect(start).toMatchObject({
      historyLoaded: false,
      historyTotal: replayEvents.length,
      historyReceived: 0,
    });
    const expected = completedHistory(replayEvents.reduce(reduceEvent, start));

    await flush(() => {
      deliver(replayEvents[0]!);
    });
    const firstPublication = currentTask();
    for (let offset = 1; offset < replayEvents.length; offset += 20) {
      const chunk = replayEvents.slice(offset, offset + 20);
      await flush(() => {
        chunk.forEach(deliver);
      });

      const progress = currentTask();
      expect(progress.historyReceived).toBe(offset + chunk.length);
      expect(progress.messages).toBe(firstPublication.messages);
      expect(progress.blocks).toBe(firstPublication.blocks);
      expect(progress.itemIdMap).toBe(firstPublication.itemIdMap);
    }

    await flush(endHistory);
    expect(currentTask()).toEqual(expected);
  });

  it("publishes a mid-replay title update immediately and resumes replay", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    const start = currentTask();
    const first = replayEvents.slice(0, 50);
    const rest = replayEvents.slice(first.length);
    const title = "Renamed during replay";

    await flush(() => {
      first.forEach(deliver);
    });
    expectLoadingView(first.length);
    await flush(() => {
      connection.onControlMessage({ type: "title_update", tid, title });
    });
    const renamed = currentTask();
    expect(renamed).toMatchObject({
      title,
      historyLoaded: false,
      historyReceived: first.length,
    });
    const expectedAtRename = { ...first.reduce(reduceEvent, start), title };
    expect(renamed.messages).toEqual(expectedAtRename.messages);

    await flush(() => {
      rest.forEach(deliver);
    });
    expect(currentTask().messages).toBe(renamed.messages);
    await flush(endHistory);
    expect(currentTask()).toEqual(
      completedHistory(rest.reduce(reduceEvent, expectedAtRename)),
    );
  });

  it("publishes history progress and the same final replay while hidden", async () => {
    await requestInitialHistory(3);
    async function flushHidden(deliverMessage: () => void) {
      await act(deliverMessage);
      expect(frames.size).toBe(0);
      manager.store.forEachTask((task) => deepFreeze(task));
    }

    browserDocument.hidden = true;
    try {
      await flushHidden(startHistory);
      const start = currentTask();
      for (const [index, event] of replayEvents.entries()) {
        await flushHidden(() => {
          deliver(event);
        });
        expect(currentTask().historyReceived).toBe(index + 1);
        expectLoadingView(index + 1);
      }
      await flushHidden(endHistory);
      expect(currentTask()).toEqual(
        completedHistory(replayEvents.reduce(reduceEvent, start)),
      );
    } finally {
      browserDocument.hidden = false;
    }
  });

  it("ignores AskUserQuestion draft updates after CAS misses and prompt changes", async () => {
    const draft = {
      answers: [{ selectedOptions: [], other: true, customText: "" }],
      comment: "",
    };
    const snapshot = {
      type: "ask_user_question" as const,
      tid,
      tool_use_id: "ask",
      questions: [
        {
          multiSelect: false,
          header: "Choice",
          question: "Choose",
          options: [],
        },
      ],
      draft,
    };
    const update = {
      type: "ask_user_draft_updated" as const,
      tid,
      tool_use_id: "ask",
      old_draft: draft,
      new_draft: {
        ...draft,
        answers: [{ ...draft.answers[0]!, customText: "Remote" }],
      },
    };

    const withoutPrompt = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(withoutPrompt);

    await flush(() => {
      connection.onControlMessage(snapshot);
    });
    const pending = currentTask();
    await flush(() => {
      connection.onControlMessage({ ...update, tool_use_id: "stale" });
    });
    expect(currentTask()).toBe(pending);

    await act(() => {
      manager.editAskUserDraft(tid, "ask", {
        ...draft,
        answers: [{ ...draft.answers[0]!, customText: "Local" }],
      });
    });
    const edited = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(edited);
  });

  const permissionToolId = "awaiting-permission";

  it("ignores permission draft updates after CAS misses and prompt changes", async () => {
    const draft = { reasonOpen: true, reason: "" };
    const update = {
      type: "permission_draft_updated",
      tid,
      tool_use_id: permissionToolId,
      old_draft: draft,
      new_draft: { ...draft, reason: "Remote" },
    } as const;

    const withoutPrompt = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(withoutPrompt);

    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt",
        tid,
        tool_use_id: permissionToolId,
        allow_for_session: false,
        deny_reason: true,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
        draft,
      });
    });
    const pending = currentTask();
    await flush(() => {
      connection.onControlMessage({ ...update, tool_use_id: "stale" });
    });
    expect(currentTask()).toBe(pending);

    await act(() => {
      manager.editPermissionDraft(tid, permissionToolId, {
        ...draft,
        reason: "Local",
      });
    });
    const edited = currentTask();
    await flush(() => {
      connection.onControlMessage(update);
    });
    expect(currentTask()).toBe(edited);
  });

  const permissionTool: ReplayEvent = {
    kind: "event",
    event: {
      type: "item/started",
      item_type: "tool_use",
      item_id: permissionToolId,
      name: "Bash",
    },
    seq: 101,
    ts: 101,
    refs: { rowBase: 101 },
  };

  function permissionStage(stage: "answered" | "accepted"): ReplayEvent {
    return {
      kind: "event",
      event: { type: "item/permission", item_id: permissionToolId, stage },
      seq: 102,
      ts: 102,
      refs: { base: 101 },
    };
  }

  function sessionView() {
    const noop = () => {};
    return h(
      TaskStoreContext.Provider,
      { value: manager.store },
      h(OverlayProvider, {
        children: h(SessionView, {
          heicConversion: { available: false },
          getHeicConversion: () => ({ available: false }),
          uuid: currentTask().uuid,
          connectionStatus: "connected",
          tasksLoading: false,
          isActive: true,
          onSend: () => true,
          onSetPaused: noop,
          onSetArchived: noop,
          onInterrupt: noop,
          onKill: noop,
          onCloseStdin: noop,
          onResume: noop,
          onFork: noop,
          initiallyOpenSettings: true,
          onCompactTask: noop,
          onUndo: noop,
          onUndoConfirm: noop,
          onUndoDismiss: noop,
          onUnsend: noop,
          onAgentDialogResponse: noop,
          onAgentDialogCancelTimeout: noop,
          onAgentDialogDraftEdit: noop,
          onAgentDialogDraftSave: noop,
          ordinaryDraftStore: manager.ordinaryDraftStore,
          draftImageUploads: createDraftImageUploads(vi.fn()),
          onAskUserDraftEdit: noop,
          onAskUserDraftSave: noop,
          onAskUserResponse: noop,
          onPermissionDraftEdit: noop,
          onPermissionDraftSave: noop,
          onPermissionPromptResponse: noop,
          onPermissionPromptCancelTimeout: noop,
          theme: "dark",
          onToggleTheme: noop,
          onToggleSidebar: noop,
        }),
      }),
    );
  }

  function renderSession() {
    return renderToString(sessionView());
  }

  it.each(["permission", "question", "dialog", "rejection"] as const)(
    "keeps the transcript read-only while a revisit awaits %s history",
    async (kind) => {
      const permission = {
        type: "permission_prompt",
        tid,
        tool_use_id: permissionToolId,
        allow_for_session: false,
        deny_reason: true,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
        draft: { reasonOpen: false, reason: "" },
      } as const;
      const ask = {
        type: "ask_user_question",
        tid,
        tool_use_id: "ask",
        questions: [
          {
            header: "Choice",
            question: "Choose",
            options: [],
            multiSelect: false,
          },
        ],
        draft: {
          answers: [{ selectedOptions: [], other: false, customText: "" }],
          comment: "",
        },
      } satisfies Parameters<
        InstanceType<typeof MockConnection>["onControlMessage"]
      >[0];
      const dialog = {
        type: "agent_dialog",
        tid,
        dialog_id: "name",
        kind: "input",
        title: "Name",
      } as const;
      const prompt =
        kind === "question" ? ask : kind === "dialog" ? dialog : permission;
      const marker =
        kind === "question"
          ? 'class="ask-user-form"'
          : kind === "dialog"
            ? "agent-dialog-form"
            : "permission-prompt";

      const operations = {
        fork: {},
        undo: { first_user: "jsonl" },
        compact: { mechanism: "claude_command", ready: true },
      } as const;
      const sendOperations = () => {
        connection.onControlMessage({
          type: "history_operations",
          tid,
          history_operations: operations,
        });
      };
      const compactButton = (html: string) => {
        const panel = document.createElement("template");
        panel.innerHTML = html;
        return [...panel.content.querySelectorAll("button")].find(
          (button) => button.textContent.trim() === "Compact",
        );
      };

      await act(() => {
        manager.retainHistory(new Set([tid]));
      });
      await requestInitialHistory(5);
      await flush(() => {
        startHistory(3);
        connection.onTaskMessage(
          tid,
          {
            ...historyUser("retained prompt"),
            history_boundary: { kind: "user", anchor: "retained prompt" },
          },
          0,
          undefined,
          { base: null },
        );
        connection.onUnconfirmedUserMessage(
          tid,
          { ...historyUser("queued prompt"), pending: true },
          "queued",
          undefined,
          false,
          1,
          undefined,
          null,
        );
        deliver({ ...permissionTool, seq: 2, refs: { rowBase: 2 } });
        sendOperations();
        connection.onControlMessage(prompt);
        endHistory();
      });
      const loaded = renderSession();
      expect(compactButton(loaded)?.disabled).toBe(false);
      expect(loaded).toContain(marker);
      expect(loaded).toContain("undo-btn");
      expect(loaded).toContain("unsend-btn");
      const checkpoint = currentTask().historyCheckpoint;
      await act(() => {
        manager.retainHistory(new Set());
      });

      expect(compactButton(renderSession())).toBeUndefined();
      await act(() => {
        sendOperations();
        connection.onControlMessage(permission);
      });
      // Run the frame if either late control was incorrectly enqueued.
      if (frames.size) await flush(() => {});
      expect(currentTask().historyOperations).toBeNull();
      expect(currentTask().pendingPermission).toBeUndefined();

      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await act(() => {
        manager.retainHistory(new Set([tid]));
        render(h(Probe, {}), root);
      });

      const expectReadOnly = () => {
        expect(currentTask().historyLoaded).toBe(false);
        expect(currentTask().historyCheckpoint).toEqual(checkpoint);
        const html = renderSession();
        expect(compactButton(html)).toBeUndefined();
        expect(html).toContain("retained prompt");
        expect(html).toContain("queued prompt");
        expect(html).not.toContain(marker);
        expect(html).not.toContain("undo-btn");
        expect(html).not.toContain("unsend-btn");
      };
      expectReadOnly();
      if (kind === "rejection") {
        await flush(() => {
          connection.onControlMessage({
            type: "error",
            tid,
            operation: "request_history",
            message: "History unavailable",
          });
        });
        expect(currentTask().historyRequests).toEqual([]);
        expectReadOnly();
        return;
      }

      await flush(() => {
        connection.onControlMessage({
          type: "task_history_resume",
          tid,
          outline: [],
          epoch: "test-epoch",
          generation: 1,
          from_length: 3,
          history_length: 3,
        });
      });
      expectReadOnly();
      await flush(() => {
        connection.onControlMessage({
          type: "task_state",
          tid,
          status_file: null,
          history_operations: {
            ...operations,
            compact: { ...operations.compact, ready: false },
          },
          mcp_status: null,
          agent_dialog: kind === "dialog" ? dialog : null,
          ask_user_question: kind === "question" ? ask : null,
          permission_prompt: kind === "permission" ? permission : null,
          permission_mode: null,
          session_status: null,
          session_status_ts: null,
          turn_working_ts: null,
        });
      });
      // Compact can reflect the new snapshot before the reply ends.
      expect(currentTask().historyLoaded).toBe(false);
      expect(compactButton(renderSession())?.disabled).toBe(true);
      await flush(() => {
        endHistory();
        sendOperations();
      });
      expect(currentTask().historyLoaded).toBe(true);
      const ready = renderSession();
      expect(compactButton(ready)?.disabled).toBe(false);
      expect(ready).toContain(marker);
      expect(ready).toContain("undo-btn");
      expect(ready).toContain("unsend-btn");
    },
  );

  it("clears the permission countdown while preserving a dirty local draft", async () => {
    const oldDraft = { reasonOpen: true, reason: "" };
    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt",
        tid,
        tool_use_id: permissionToolId,
        allow_for_session: false,
        deny_reason: true,
        tool_name: "Bash",
        name: "Bash",
        input: { command: "echo test" },
        expires_at: Date.now() + 60_000,
        draft: oldDraft,
      });
    });
    const localDraft = { ...oldDraft, reason: "Local text" };
    await act(() => {
      manager.editPermissionDraft(tid, permissionToolId, localDraft);
    });
    expect(renderSession()).toContain("permission-prompt-timeout");

    await flush(() => {
      connection.onControlMessage({
        type: "permission_prompt_timeout_cancelled",
        tid,
        tool_use_id: permissionToolId,
      });
      connection.onControlMessage({
        type: "permission_draft_updated",
        tid,
        tool_use_id: permissionToolId,
        old_draft: oldDraft,
        new_draft: { ...oldDraft, reason: "Remote text" },
      });
    });

    expect(currentTask().pendingPermission?.draft).toEqual(localDraft);
    const html = renderSession();
    expect(html).not.toContain("permission-prompt-timeout");
    expect(html).toContain("Local text");
  });

  function expectLoadingView(expectedReceived: number) {
    const published = currentTask();
    const live = getLiveTaskForTest!(tid)!;
    expect(live.historyLoaded).toBe(false);
    expect(loadingView(published)).toEqual({
      hasMessages: live.messages.length > 0,
    });
    expect(published.historyReceived).toBe(expectedReceived);
    expect(published.historyTotal).toBe(live.historyTotal);
  }

  it("publishes each replace-replay change to the loading view", async () => {
    await requestInitialHistory(3);
    const receiptNonce = "receipt";
    const echoNonce = "echo";
    const controlNonce = "correlation";

    const step = async (received: number, receive: () => void) => {
      await flush(receive);
      expectLoadingView(received);
    };
    const receipt = (
      nonce: string | undefined,
      seq: number,
      base: number | null,
    ) => {
      connection.onUnconfirmedUserMessage(
        tid,
        historyUser("receipt"),
        nonce,
        "receipt-native",
        false,
        seq,
        undefined,
        base,
      );
    };
    await step(0, () => {
      startHistory(8);
    });
    await step(1, () => {
      receipt(receiptNonce, 1, null);
    });
    await step(2, () => {
      receipt("numeric-base-receipt", 2, 1);
    });
    await step(3, () => {
      connection.onTaskMessage(
        tid,
        { ...historyUser("early"), browser_nonce: echoNonce },
        3,
        3,
        { base: null },
      );
    });
    await step(4, () => {
      connection.onTaskMessage(
        tid,
        { ...historyUser("correlation-only"), correlation_id: controlNonce },
        4,
        4,
        { base: null },
      );
    });
    await step(5, () => {
      connection.onTaskMessage(
        tid,
        {
          type: "user_message/consumed",
          uuid: "receipt",
          correlation_id: receiptNonce,
          consumed_as: "steering",
        },
        5,
        5,
        { base: 1 },
      );
    });
    await step(6, () => {
      receipt(echoNonce, 6, 3);
    });
    await step(7, () => {
      deliver(permissionTool);
    });
    await step(8, () => {
      deliver(permissionStage("accepted"));
    });
    await flush(endHistory);
  });

  it.each(
    (["claude", "codex"] as const).flatMap((driver) =>
      [0, 7, 42, 673].map((seed) => ({ driver, seed })),
    ),
  )(
    "publishes every loading view for $driver replay seed $seed",
    async ({ driver, seed }) => {
      await requestInitialHistory(3);
      // replayStream generates an unbounded sequence of turns.
      const operations: ReplayOperation[] = [];
      for (const operation of replayStream(driver, seed)) {
        operations.push(operation);
        if (operations.length === 200) break;
      }
      await flush(() => {
        startHistory(operations.length);
      });
      expectLoadingView(0);
      const sequenceByOriginal = new Map<number, number>();
      let seq = 0;
      const remap = (base: number | null | undefined) =>
        base == null ? base : sequenceByOriginal.get(base)!;
      for (const operation of operations) {
        if (operation.kind === "event") {
          sequenceByOriginal.set(operation.seq, seq);
          const refs = operation.refs;
          await flush(() => {
            deliver({
              ...operation,
              seq: seq++,
              refs: refs && {
                ...refs,
                base: remap(refs.base),
                anchorBase: remap(refs.anchorBase),
                launcherBase: remap(refs.launcherBase),
                rowBase: remap(refs.rowBase),
              },
            });
          });
        } else {
          await flush(() => {
            deliverEventPatch(
              operation.event.history_boundary ?? null,
              sequenceByOriginal.get(operation.seq)!,
              seq++,
            );
          });
        }
        expectLoadingView(seq);
      }
      await flush(endHistory);
    },
  );

  it("keeps the same write batch open until the replay is published", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    await flush(() => {
      deliver(replayEvents[0]!);
    });
    const object = vi.spyOn(WriteBatch.prototype, "object");
    const close = vi.spyOn(WriteBatch.prototype, "close");
    try {
      await flush(() => {
        replayEvents.slice(1, 50).forEach(deliver);
      });
      expect(object).toHaveBeenCalled();
      const [batch] = object.mock.contexts;
      expect(close).not.toHaveBeenCalled();

      object.mockClear();
      await flush(() => {
        replayEvents.slice(50).forEach(deliver);
      });
      expect(object).toHaveBeenCalled();
      expect(new Set(object.mock.contexts)).toEqual(new Set([batch]));
      expect(close).not.toHaveBeenCalled();

      await flush(endHistory);
      expect(close).toHaveBeenCalledTimes(1);
      expect(close.mock.contexts[0]).toBe(batch);
    } finally {
      object.mockRestore();
      close.mockRestore();
    }
  });

  it("closes the replay batch and clears the task store on unmount before the connection closes", async () => {
    await requestInitialHistory(3);
    await flush(startHistory);
    await flush(() => {
      deliver(replayEvents[0]!);
    });
    expect(currentTask()).toMatchObject({
      historyLoaded: false,
      historyReceived: 1,
    });

    await flush(() => {
      deliver(replayEvents[1]!);
    });
    const close = vi.spyOn(WriteBatch.prototype, "close");
    const disconnect = vi
      .spyOn(connection, "disconnect")
      .mockImplementation(() => {
        expect(close).toHaveBeenCalledOnce();
        expect(manager.getByTid(tid)).toBeUndefined();
      });
    try {
      await act(() => {
        render(null, root);
        expect(disconnect).toHaveBeenCalledOnce();
      });
    } finally {
      disconnect.mockRestore();
      close.mockRestore();
      // Deliver the delayed close after checking synchronous teardown.
      connection.onStatusChange("disconnected");
    }
  });

  it.each([true, false])(
    "only restores the withdrawn draft for its requester across a normal reload (requester %s)",
    async (requester) => {
      await requestInitialHistory(3);
      const prompt = "Withdraw this recorded steering prompt";
      const queued = {
        type: "item/started",
        item_type: "user_message",
        item_id: "cc-user-msg",
        pending: true,
        content: [{ type: "text", text: prompt }],
      } satisfies ReplayEvent["event"];
      const nonce = "withdraw-reset-nonce";
      await flush(() => {
        startHistory(1);
        connection.onUnconfirmedUserMessage(
          tid,
          queued,
          nonce,
          undefined,
          false,
          undefined,
          undefined,
          null,
        );
        endHistory();
      });
      expect(currentTask().messages).toContainEqual(
        expect.objectContaining({ nonce, ackState: 3 }),
      );
      if (requester) {
        await act(() => {
          manager.unsendMessage(tid, nonce);
        });
        expect(connection.unsendMessage).toHaveBeenCalledWith(tid, nonce);
      }
      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "exit",
        });
      });
      await flush(() => {
        startHistory(1);
        deliverFixtureEvent(
          connection.onTaskMessage,
          tid,
          {
            type: "user_message/consumed",
            uuid: "withdrawn-native",
            consumed_as: "cancelled",
            correlation_id: nonce,
          },
          0,
          1,
          { base: null },
        );
        endHistory();
      });
      expect(manager.readInputDraft(tid)).toBe(requester ? prompt : "");
    },
  );

  describe("wire stderr adjacency", () => {
    it("groups live stderr the same as persisted replay across a live session status", async () => {
      await requestInitialHistory(3);
      const first = { type: "process/stderr", text: "first" } as const;
      const second = { type: "process/stderr", text: "second" } as const;
      await flush(() => {
        startHistory(0);
        endHistory();
        deliverFixtureEvent(connection.onTaskMessage, tid, first, 0);
        // The pipeline broadcasts status without a sequence and does not
        // include it in the stored bundle.
        deliverFixtureEvent(connection.onTaskMessage, tid, {
          type: "session/status",
          status: "busy",
        });
        deliverFixtureEvent(connection.onTaskMessage, tid, second, 1);
      });
      const stderrContent = () =>
        currentTask()
          .messages.filter(({ subtype }) => subtype === "stderr")
          .map(({ content }) => content);
      const live = stderrContent();
      expect(currentTask().sessionStatus).not.toBeNull();

      path = `/source/project/task/${tid}`;
      vi.stubGlobal("location", { pathname: path });
      await flush(() => {
        connection.onControlMessage({
          type: "task_reload",
          tid,
          reason: "exit",
        });
      });
      await flush(() => {
        startHistory(2);
        deliverFixtureEvent(connection.onTaskMessage, tid, first, 0);
        deliverFixtureEvent(connection.onTaskMessage, tid, second, 1);
        endHistory();
      });
      expect(stderrContent()).toEqual([
        [{ type: "text", text: "first\nsecond" }],
      ]);
      expect(live).toEqual(stderrContent());
    });

    it.each([false, true])(
      "separates stderr around an unconfirmed user frame (live=%s)",
      async (live) => {
        await requestInitialHistory(3);
        await flush(() => {
          startHistory(live ? 1 : 3);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            0,
          );
          if (live)
            connection.onControlMessage({ type: "task_history_end", tid });
        });
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            {
              type: "item/started",
              item_type: "user_message",
              item_id: "pending",
              content: [{ type: "text", text: "intervening user input" }],
            },
            "new-submission",
            undefined,
            undefined,
            1,
            undefined,
            null,
          );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            2,
          );
          if (!live)
            connection.onControlMessage({ type: "task_history_end", tid });
        });
        expect(currentTask().historyLoaded).toBe(true);
        expect(currentTask().messages.map((message) => message.type)).toEqual([
          "system",
          "user",
          "system",
        ]);
      },
    );

    it.each(["inside", "outside"] as const)(
      "separates stderr across a stored receipt whose numeric base is %s the window",
      async (target) => {
        await requestInitialHistory(3);
        await flush(() => {
          const hasTarget = target === "inside";
          startWindow(hasTarget ? 9 : 10, hasTarget ? 2 : 1, 11);
          if (target === "inside")
            deliverFixtureEvent(
              connection.onTaskMessage,
              tid,
              { ...historyUser("older"), correlation_id: "matched-nonce" },
              9,
              undefined,
              { base: null },
            );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            10,
          );
          endHistory();
        });
        await flush(() => {
          connection.onUnconfirmedUserMessage(
            tid,
            historyUser("receipt"),
            "matched-nonce",
            undefined,
            true,
            11,
            "matched-nonce",
            target === "inside" ? 9 : 8,
          );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            12,
          );
        });
        expect(
          currentTask()
            .messages.filter((row) => row.subtype === "stderr")
            .map((row) => row.content),
        ).toEqual([
          [{ type: "text", text: "first" }],
          [{ type: "text", text: "second" }],
        ]);
      },
    );

    it.each(["turn/working", "receipt"] as const)(
      "keeps stderr grouped across a buffered pre-window %s frame",
      async (kind) => {
        await requestInitialHistory(3);
        await flush(() => {
          startWindow(2, 1, 3);
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "first" },
            2,
          );
          endHistory();
        });
        await flush(() => {
          if (kind === "receipt")
            connection.onUnconfirmedUserMessage(
              tid,
              historyUser("buffered"),
              "buffered-nonce",
              undefined,
              false,
              1,
              undefined,
              null,
            );
          else
            deliverFixtureEvent(
              connection.onTaskMessage,
              tid,
              { type: "turn/working" },
              1,
            );
          deliverFixtureEvent(
            connection.onTaskMessage,
            tid,
            { type: "process/stderr", text: "second" },
            3,
          );
        });
        expect(
          currentTask().messages.map(({ subtype, seq, content }) => ({
            subtype,
            seq,
            content,
          })),
        ).toEqual([
          {
            subtype: "stderr",
            seq: [2, 3],
            content: [{ type: "text", text: "first\nsecond" }],
          },
        ]);
      },
    );
  });
});
