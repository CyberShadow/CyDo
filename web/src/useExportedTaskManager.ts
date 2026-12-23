// Static task manager for exported HTML files — no WebSocket, no live updates.

import { TaskStore } from "./taskStore";
import { useState, useEffect, useRef, useCallback } from "preact/hooks";
import type { TaskManager, TypeInfo } from "./useSessionManager";
import type {
  SequencedUserReceipt,
  TaskEventSeqEnvelope,
  TaskCatalogRow,
  TaskDetails,
} from "./protocol";
import { makeTaskState } from "./types";
import type { TaskState } from "./types";
import { dispatchServerFrame } from "./frameDispatch";
import {
  reduceTaskEventIn,
  reduceUnconfirmedUserMessageIn,
} from "./taskFrames";
import { WriteBatch } from "./writeBatch";
import { createOrdinaryDraftStore } from "./ordinaryDraftStore";

type ExportTaskEntry = Pick<TaskCatalogRow, "tid"> &
  Partial<
    Pick<
      TaskCatalogRow & TaskDetails,
      | "alive"
      | "resumable"
      | "title"
      | "workspace"
      | "project_path"
      | "parent_tid"
      | "relation_type"
      | "status"
      | "ending"
      | "canKill"
      | "browse_only"
      | "import_workspaces"
      | "import_unavailable_reason"
      | "killScope"
      | "task_type"
      | "archived"
      | "archiving"
      | "created_at"
      | "last_active"
      | "agent_name"
      | "driver"
      | "entry_point"
    >
  >;

type ExportEventEnvelope = TaskEventSeqEnvelope | SequencedUserReceipt;

interface ExportData {
  tasks: ExportTaskEntry[];
  events?: Record<string, ExportEventEnvelope[]>;
  typeInfo?: TypeInfo[];
}

interface ParsedExportData {
  data: ExportData | null;
  error: string | null;
}

export function parseExportDataText(text: string | null): ParsedExportData {
  if (!text || text.trim().length === 0) {
    return { data: null, error: "Missing embedded export data." };
  }
  try {
    const parsed = JSON.parse(text) as unknown;
    if (
      !parsed ||
      typeof parsed !== "object" ||
      !Array.isArray((parsed as ExportData).tasks)
    ) {
      return { data: null, error: "Invalid embedded export data format." };
    }
    return { data: parsed as ExportData, error: null };
  } catch {
    return { data: null, error: "Failed to parse embedded export data." };
  }
}

function buildTasksFromExportData(data: ExportData): Map<string, TaskState> {
  const taskMap = new Map<string, TaskState>();
  for (const entry of data.tasks) {
    let state = makeTaskState(
      entry.tid,
      entry.alive ?? false,
      entry.resumable ?? false,
      entry.title,
      true, // historyLoaded
      entry.workspace,
      entry.project_path,
      entry.parent_tid,
      entry.relation_type,
      entry.status ?? "completed",
      false, // isProcessing
      entry.ending ?? false,
      false, // needsAttention
      false, // hasPendingQuestion
      entry.task_type,
      entry.archived ?? false,
      entry.created_at,
      entry.last_active,
      entry.agent_name,
      entry.entry_point,
      entry.archiving ?? false,
      entry.canKill ?? entry.alive ?? false,
      entry.killScope ?? undefined,
      entry.driver ?? undefined,
    );
    state.importWorkspaces = entry.import_workspaces ?? undefined;
    state.importUnavailableReason = entry.import_unavailable_reason;
    state.browseOnly =
      state.status === "importable"
        ? !state.importWorkspaces?.length
        : (entry.browse_only ?? false);
    const batch = new WriteBatch();
    const events = data.events?.[String(entry.tid)] ?? [];
    for (const frame of events) {
      dispatchServerFrame(
        { ...frame },
        {
          onTaskMessage: (_tid, event, seq, _ts, refs) => {
            state = reduceTaskEventIn(
              batch,
              state,
              event,
              seq,
              undefined,
              refs,
            );
          },
          onUnconfirmedUserMessage: (
            _tid,
            event,
            nonce,
            uuid,
            acked,
            seq,
            correlation,
            base,
          ) => {
            state = reduceUnconfirmedUserMessageIn(
              batch,
              state,
              event,
              nonce,
              uuid,
              acked,
              seq,
              correlation,
              base,
            );
          },
          onControlMessage: null,
          reportClientError: (message) => {
            throw new Error(message);
          },
        },
      );
    }
    batch.close();
    taskMap.set(state.uuid, state);
  }
  return taskMap;
}

const noop = () => {
  // no-op for read-only export
};

export function useExportedTaskManager(): TaskManager {
  const [store] = useState(() => new TaskStore());
  const [ordinaryDraftStore] = useState(createOrdinaryDraftStore);
  const [activeTaskId, setActiveTaskIdState] = useState<string | null>(null);
  const activeTaskIdRef = useRef<string | null>(null);
  const [typeInfo, setTypeInfo] = useState<TypeInfo[]>([]);
  const [exportLoadError, setExportLoadError] = useState<string | null>(null);

  useEffect(() => {
    const el = document.getElementById("cydo-export-data");
    const parsed = parseExportDataText(el?.textContent ?? null);
    if (!parsed.data) {
      setExportLoadError(parsed.error);
      return;
    }
    const data = parsed.data;
    try {
      const taskMap = buildTasksFromExportData(data);
      store.publish(taskMap, "always");
      setExportLoadError(null);
      if (data.typeInfo) setTypeInfo(data.typeInfo);

      const hash = window.location.hash;
      const match = hash.match(/^#task\/(\d+)$/);
      if (match) {
        activeTaskIdRef.current = match[1]!;
        setActiveTaskIdState(match[1]!);
      } else if (taskMap.size > 0) {
        const firstState = Array.from(taskMap.values()).sort(
          (a, b) => (a.tid ?? 0) - (b.tid ?? 0),
        )[0];
        const firstTid =
          firstState?.tid != null ? String(firstState.tid) : null;
        if (firstTid) {
          activeTaskIdRef.current = firstTid;
          setActiveTaskIdState(firstTid);
        }
      }
    } catch {
      setExportLoadError("Failed to load embedded export data.");
      store.clear();
    }
  }, [store]);

  useEffect(() => {
    const onHashChange = () => {
      const hash = window.location.hash;
      const match = hash.match(/^#task\/(\d+)$/);
      const id = match ? match[1]! : null;
      activeTaskIdRef.current = id;
      setActiveTaskIdState(id);
    };
    window.addEventListener("hashchange", onHashChange);
    return () => {
      window.removeEventListener("hashchange", onHashChange);
    };
  }, []);

  const setActiveTaskId = useCallback((id: string) => {
    activeTaskIdRef.current = id;
    setActiveTaskIdState(id);
    window.location.hash = `task/${id}`;
  }, []);

  const taskTypesFor = useCallback(() => typeInfo, [typeInfo]);
  const getTaskHref = useCallback((id: string) => `#task/${id}`, []);

  const getByTid = useCallback((tid: number) => store.getByTid(tid), [store]);

  return {
    store,
    ordinaryDraftStore,
    readInputDraft: () => "",
    activeTaskId,
    automaticSelection: false,
    getActiveTaskId: () => activeTaskIdRef.current,
    setActiveTaskId,
    retainHistory: noop,
    connected: false,
    connectionStatus: "disconnected",
    connectionWait: null,
    signedOut: false,
    tasksLoaded: true,
    loadingOtherTasks: false,
    isCatalogTaskConfirmed: () => true,
    canActivateSuggestion: () => false,
    send: () => false,
    interrupt: noop,
    kill: noop,
    setPaused: noop,
    checkConditionWait: noop,
    closeStdin: noop,
    resume: noop,
    promote: noop,
    fork: noop,
    undo: noop,
    undoPreview: noop,
    expandHistory: noop,
    loadMoreHistory: noop,
    loadAllHistory: noop,
    unsendMessage: noop,
    sendNow: noop,
    pendingSendNow: new Set<string>(),
    recallOutboxItem: noop,
    backgroundToolCall: noop,
    compactTask: noop,
    approveRetry: noop,
    undoConfirm: noop,
    undoDismiss: noop,
    dismissAttention: noop,
    taskSettings: new Map(),
    taskPrompts: {},
    requestTaskSettings: () => {},
    requestDiskUsage: () => {},
    requestDiskCleanup: () => {},
    requestMcpStatus: () => Promise.resolve(undefined),
    mcpReconnect: () => Promise.resolve(undefined),
    mcpToggle: () => Promise.resolve(undefined),
    onExistingOverridesChange: () => {},
    onExistingAgentChange: () => {},
    onExistingTaskTypeChange: () => {},
    pendingTitleSaves: new Set<number>(),
    setTaskTitle: noop,
    setArchived: noop,
    saveDraft: () => false,
    editAskUserDraft: noop,
    saveAskUserDraft: noop,
    sendAgentDialogResponse: noop,
    sendAgentDialogCancelTimeout: noop,
    sendAskUserResponse: noop,
    editPermissionDraft: noop,
    savePermissionDraft: noop,
    editAgentDialogDraft: noop,
    saveAgentDialogDraft: noop,
    sendPermissionPromptResponse: noop,
    sendPermissionPromptCancelTimeout: noop,
    editMessage: noop,
    editRawEvent: noop,
    draftRoute: null,
    draftComposer: null,
    showNewTask: false,
    hasNewTaskRow: () => false,
    projectBrowseOnly: false,
    routeProjectNotFound: null,
    workspaces: [],
    entryPoints: [],
    typeInfo,
    taskTypesFor,
    taskTypeInfo: () => undefined,
    agents: [],
    defaultTaskType: "",
    activeWorkspace: null,
    activeProject: null,
    notices: {},
    localNotices: {},
    agentUsage: {},
    serverError: null,
    dismissServerError: noop,
    devMode: false,
    ui: {},
    customCss: undefined,
    heicConversion: { available: false, reason: "exported view" },
    getHeicConversion: () => ({ available: false, reason: "exported view" }),
    exportLoadError,
    navigateHome: noop,
    navigateToProject: noop,
    navigateToNewTask: noop,
    getProjectHref: () => "#",
    getTaskHref,
    getByTid,
    refreshWorkspaces: noop,
    scanState: "idle",
  };
}
