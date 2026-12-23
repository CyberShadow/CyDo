import type { CatalogCheckpoint } from "./catalogSync";
import { CatalogRevision } from "./catalogRevision";
import { parseTaskId, readBrowserRoute } from "./routing";
import { serverEndpoints } from "./serverEndpoints";
import {
  nextReconnectProbeDelay,
  RECONNECT_PROBE_INITIAL_MS,
} from "./reconnectPolicy";
import type {
  AgentDialogCancelTimeoutRequest,
  AgentDialogResponseRequest,
  CatalogKeyMessage,
  LocateQuestionEventRequest,
  QuestionEventRef,
  RemoveDraftImagesRequest,
  RequestHistory,
  RecallOutboxItemRequest,
  SendNowRequest,
  SealDraftRequest,
  SetAskUserDraftRequest,
  SetDraftRequest,
  SetPermissionDraftRequest,
  SetAgentDialogDraftRequest,
} from "./generated/protocol";
import type {
  AgnosticEvent,
  AskUserQuestionDraft,
  ControlMessage,
  DeniedCall,
  WsRequest,
  WsMessage,
  PermissionPromptDraft,
  WebSocketAttemptStatus,
  TaskOverrides,
} from "./protocol";
import {
  dispatchServerFrame,
  ServerFrameGate,
  type HistoryReferences,
} from "./frameDispatch";

// This module holds stateful class instances that can't be hot-replaced.
// Force a full page reload when it changes.
if (import.meta.hot) import.meta.hot.invalidate();

export type ConnectionStatus = "connecting" | "connected" | "disconnected";

export type { DraftSaveTrigger } from "./protocol";

/**
 * What the page knows while it has no live connection. "reading" means the
 * first dial has waited noticeably long for the saved task list. "unreachable"
 * means a reconnect probe failed and no dial is pending. "opening" and "delayed"
 * follow an HTTP answer from the server; "delayed" adds that the server had not
 * seen the WebSocket attempt some seconds after it was started.
 */
export type ConnectionStage =
  | "connecting"
  | "reading"
  | "unreachable"
  | "opening"
  | "delayed";

export interface ConnectionWait {
  stage: ConnectionStage;
  /**
   * When the page was loaded or the connection was lost, on the
   * performance.now() clock.
   */
  since: number;
}

const WEBSOCKET_DELAY_CHECK_MS = 3000;
/** A read of the saved task list that ends sooner is not mentioned. */
const CATALOG_READ_SHOWN_AFTER_MS = 1000;

let pageLoadClaimed = false;

/**
 * The page's first connection has been waited for since the page was loaded,
 * which is the clock's origin. A later one, after the app remounts, has not.
 */
function initialWaitStart(): number {
  const since = pageLoadClaimed ? performance.now() : 0;
  pageLoadClaimed = true;
  return since;
}

/** A catalog base; keyId names the key of one that comes from the cache. */
export type CatalogOffer = CatalogCheckpoint & { keyId?: string };

export class Connection {
  constructor(
    private readonly frontendBuildId = "",
    private readonly wantsFocusHistory: (tid: number) => boolean = () => false,
    private readonly catalogBase: () => CatalogOffer | undefined = () =>
      undefined,
  ) {}

  /** The task the current socket asked the server to focus, or 0. */
  focusTid = 0;

  private status: ConnectionStatus = "connecting";
  private wait: ConnectionWait | null = {
    stage: "connecting",
    since: initialWaitStart(),
  };
  private ws: WebSocket | null = null;
  private probeDelay = RECONNECT_PROBE_INITIAL_MS;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private delayCheckTimer: ReturnType<typeof setTimeout> | undefined;
  private catalogReadTimer: ReturnType<typeof setTimeout> | undefined;
  private disposed = false;
  private socketGeneration = 0;
  private teardownRawFrameGate: (() => void) | null = null;

  onFrameFailure: (() => void) | null = null;
  onCatalogKey: ((message: CatalogKeyMessage) => void) | null = null;
  /** A catalog frame of a full bootstrap, up to and including its completion. */
  onBootstrapFrame: ((frame: string | ArrayBuffer) => void) | null = null;

  onTaskMessage:
    | ((
        tid: number,
        event: AgnosticEvent,
        seq?: number,
        ts?: number,
        refs?: HistoryReferences,
        cursor?: number,
      ) => void)
    | null = null;
  onUnconfirmedUserMessage:
    | ((
        tid: number,
        msg: AgnosticEvent,
        browserNonce?: string,
        nativeUuid?: string,
        agentAcked?: boolean,
        seq?: number,
        correlationId?: string,
        base?: number | null,
      ) => void)
    | null = null;
  onControlMessage: ((msg: ControlMessage) => void) | null = null;
  onProtocolMismatch: ((serverBuildId: string | null) => void) | null = null;
  onWaitChange: ((wait: ConnectionWait | null) => void) | null = null;
  onSessionEnded: (() => void) | null = null;
  onStatusChange: ((status: ConnectionStatus) => void) | null = null;
  onClientError: ((message: string) => void) | null = null;

  private reportClientError(message: string, detail?: unknown) {
    this.onClientError?.(message);
    if (detail !== undefined) {
      console.warn(message, detail);
      return;
    }
    console.warn(message);
  }

  private summarizePayload(payload: string): string {
    const oneLine = payload.replace(/\s+/g, " ").trim();
    if (!oneLine) return "(empty payload)";
    if (oneLine.length <= 240) return oneLine;
    return `${oneLine.slice(0, 240)}...`;
  }

  /** The first dial waits for the saved task list; connect() ends the wait. */
  awaitSavedCatalog() {
    this.onWaitChange?.(this.wait);
    this.catalogReadTimer = setTimeout(() => {
      this.setStage("reading");
    }, CATALOG_READ_SHOWN_AFTER_MS);
  }

  connect() {
    this.cancelDelayCheck();
    clearTimeout(this.catalogReadTimer);
    if (this.wait?.stage === "reading") this.setStage("connecting");
    this.teardownRawFrameGate?.();
    this.teardownRawFrameGate = null;
    const generation = ++this.socketGeneration;

    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const url = new URL(`${proto}//${location.host}${serverEndpoints.ws}`);
    if (this.frontendBuildId)
      url.searchParams.set("build_id", this.frontendBuildId);
    const focus = parseTaskId(readBrowserRoute().tid);
    this.focusTid = 0;
    if (focus !== null && focus > 0 && focus <= 2_147_483_647) {
      this.focusTid = focus;
      url.searchParams.set("focus", String(focus));
      if (this.wantsFocusHistory(focus))
        url.searchParams.set("focus_history", "1");
    }
    const base = this.catalogBase();
    if (base) {
      url.searchParams.set("catalog_epoch", base.epoch);
      url.searchParams.set("catalog_rev", String(base.rev));
      if (base.keyId !== undefined)
        url.searchParams.set("catalog_key", base.keyId);
    }
    const attempt = Array.from(
      crypto.getRandomValues(new Uint8Array(16)),
      (byte) => byte.toString(16).padStart(2, "0"),
    ).join("");
    url.searchParams.set("attempt", attempt);
    const ws = new WebSocket(url.href);
    this.ws = ws;
    this.status = "connecting";
    ws.binaryType = "arraybuffer";
    this.onWaitChange?.(this.wait);

    type RawFrame = string | ArrayBuffer;
    let firstTaskListSeen = false;
    let collectingBootstrap = true;
    const catalogRevision = new CatalogRevision(base);
    let gatePaused = false;
    let queuedFrames: RawFrame[] = [];
    let firstAnimationFrame: number | null = null;
    let secondAnimationFrame: number | null = null;
    let acceptingRawFrames = true;
    const isCurrent = () =>
      !this.disposed && this.socketGeneration === generation && this.ws === ws;
    const isConnecting = () =>
      isCurrent() && ws.readyState === WebSocket.CONNECTING;
    this.delayCheckTimer = setTimeout(() => {
      if (!isConnecting()) return;
      void fetch(`${serverEndpoints.webSocketAttempt}?attempt=${attempt}`, {
        cache: "no-store",
      })
        .then(async (response) => {
          if (response.status !== 200) return;
          const { seen } = (await response.json()) as WebSocketAttemptStatus;
          if (isConnecting()) this.setStage(seen ? "opening" : "delayed");
        })
        // Without an answer the check says nothing about the pending dial.
        .catch(() => null);
    }, WEBSOCKET_DELAY_CHECK_MS);
    ws.onopen = () => {
      if (!isCurrent()) return;
      this.cancelDelayCheck();
      this.setStage("opening");
    };

    const canDispatchRawFrames = () => acceptingRawFrames && isCurrent();
    const cancelGateFrames = () => {
      if (firstAnimationFrame !== null) {
        cancelAnimationFrame(firstAnimationFrame);
        firstAnimationFrame = null;
      }
      if (secondAnimationFrame !== null) {
        cancelAnimationFrame(secondAnimationFrame);
        secondAnimationFrame = null;
      }
    };
    const clearPausedGate = () => {
      cancelGateFrames();
      queuedFrames = [];
      gatePaused = false;
    };
    const drainQueuedFrames = () => {
      if (!canDispatchRawFrames() || !gatePaused) return;
      cancelGateFrames();
      gatePaused = false;
      const frames = queuedFrames;
      queuedFrames = [];
      for (const frame of frames) {
        if (!canDispatchRawFrames()) return;
        dispatchFrame(frame);
      }
    };
    const onVisibilityChange = () => {
      if (document.hidden && gatePaused) drainQueuedFrames();
    };
    const teardownRawFrameGate = () => {
      acceptingRawFrames = false;
      clearPausedGate();
      document.removeEventListener("visibilitychange", onVisibilityChange);
      if (this.teardownRawFrameGate === teardownRawFrameGate)
        this.teardownRawFrameGate = null;
    };
    this.teardownRawFrameGate = teardownRawFrameGate;
    document.addEventListener("visibilitychange", onVisibilityChange);

    const scheduleGateRelease = () => {
      firstAnimationFrame = requestAnimationFrame(() => {
        firstAnimationFrame = null;
        if (!canDispatchRawFrames() || !gatePaused) return;
        secondAnimationFrame = requestAnimationFrame(() => {
          secondAnimationFrame = null;
          if (!canDispatchRawFrames() || !gatePaused) return;
          drainQueuedFrames();
        });
      });
    };

    const protocolGate = new ServerFrameGate(
      (serverBuildId) => {
        teardownRawFrameGate();
        this.onProtocolMismatch?.(serverBuildId);
      },
      () => {
        this.probeDelay = RECONNECT_PROBE_INITIAL_MS;
        this.status = "connected";
        this.wait = null;
        this.onWaitChange?.(this.wait);
        this.onStatusChange?.(this.status);
      },
    );

    const dispatchFrame = (data: RawFrame) => {
      let text = "";
      const frameState = { armedGate: false };
      try {
        const decodeStart = performance.now();
        text = typeof data === "string" ? data : new TextDecoder().decode(data);
        const parseStart = performance.now();
        const raw = JSON.parse(text) as Record<string, unknown>;
        const parseEnd = performance.now();
        // Kept out of dispatch, whose failures log the frame: the key must
        // never be logged. Before the gate opens it is dropped.
        if (raw.type === "catalog_key") {
          if (protocolGate.isOpen)
            this.onCatalogKey?.(raw as unknown as CatalogKeyMessage);
          return;
        }
        dispatchServerFrame(
          raw,
          {
            onControlMessage: (message) => {
              catalogRevision.observe(message);
              if (message.type === "tasks_resume") collectingBootstrap = false;
              else if (
                collectingBootstrap &&
                (message.type === "tasks_list" ||
                  message.type === "task_updated" ||
                  message.type === "task_catalog_updated" ||
                  message.type === "task_deleted")
              ) {
                // Before dispatching, which can apply the completion at once.
                this.onBootstrapFrame?.(data);
                if (message.type === "tasks_list" && message.complete)
                  collectingBootstrap = false;
              }
              if (
                message.type === "tasks_list" ||
                message.type === "tasks_resume"
              ) {
                const kind =
                  message.type === "tasks_list" ? "tasks-list" : "tasks-resume";
                performance.measure(`cydo:${kind}:decode`, {
                  start: decodeStart,
                  end: parseStart,
                });
                performance.measure(`cydo:${kind}:parse`, {
                  start: parseStart,
                  end: parseEnd,
                });
                if (message.type === "tasks_list" && !firstTaskListSeen) {
                  firstTaskListSeen = true;
                  if (!document.hidden) {
                    gatePaused = true;
                    frameState.armedGate = true;
                    scheduleGateRelease();
                  }
                }
              }
              this.dispatchControlMessage(message);
            },
            onTaskMessage: this.onTaskMessage,
            onUnconfirmedUserMessage: this.onUnconfirmedUserMessage,
            reportClientError: (message, detail) => {
              this.onFrameFailure?.();
              this.reportClientError(message, detail);
            },
          },
          protocolGate,
        );
      } catch (e) {
        this.onFrameFailure?.();
        protocolGate.accept(null);
        if (frameState.armedGate) clearPausedGate();
        if (!text)
          text =
            typeof data === "string" ? data : new TextDecoder().decode(data);
        this.reportClientError(
          `Failed to parse WebSocket message: ${this.summarizePayload(text)}`,
          e,
        );
      }
    };

    ws.onclose = () => {
      teardownRawFrameGate();
      if (!isCurrent()) return;
      this.cancelDelayCheck();
      if (this.status === "connected") {
        this.status = "disconnected";
        this.wait = { stage: "connecting", since: performance.now() };
        this.onWaitChange?.(this.wait);
        this.onStatusChange?.(this.status);
      } else {
        // This attempt failed, so nothing is being opened until the next one.
        this.setStage("connecting");
      }
      this.scheduleServerProbe(isCurrent);
    };

    ws.onerror = () => {
      teardownRawFrameGate();
      if (!isCurrent()) return;
      ws.close();
    };

    ws.onmessage = (ev) => {
      if (!canDispatchRawFrames()) return;
      const data = ev.data as RawFrame;
      if (gatePaused) {
        queuedFrames.push(data);
        return;
      }
      dispatchFrame(data);
    };
  }

  /** Drop the current socket and dial again. */
  restart() {
    this.teardownRawFrameGate?.();
    this.ws?.close();
    if (this.status === "connected") {
      this.status = "disconnected";
      this.onStatusChange?.(this.status);
    }
    this.connect();
  }

  private dispatchControlMessage(message: ControlMessage) {
    this.onControlMessage?.(message);
  }

  private send(
    data:
      | WsRequest
      | AgentDialogResponseRequest
      | AgentDialogCancelTimeoutRequest,
  ): boolean {
    if (this.status === "connected" && this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(data));
      return true;
    }
    return false;
  }

  writeComposer(request: SetDraftRequest | SealDraftRequest) {
    return this.send(request);
  }

  recallOutboxItem(request: RecallOutboxItemRequest) {
    return this.send(request);
  }

  setTaskTitle(tid: number, title: string, correlation_id: string) {
    this.send({ type: "set_task_title", tid, title, correlation_id });
  }

  setTaskOverrides(
    tid: number,
    overrides: TaskOverrides,
    correlation_id: string,
  ) {
    this.send({
      type: "set_task_overrides",
      tid,
      overrides,
      correlation_id,
    });
  }

  requestTaskPrompts(tid: number, content: string) {
    this.send({ type: "request_task_prompts", tid, content });
  }

  requestDiskUsage(tid: number, correlation_id: string) {
    return this.send({ type: "request_disk_usage", tid, correlation_id });
  }

  requestDiskCleanup(tid: number, correlation_id: string) {
    return this.send({ type: "request_disk_cleanup", tid, correlation_id });
  }

  requestMcpStatus(tid: number, correlation_id: string) {
    return this.send({ type: "request_mcp_status", tid, correlation_id });
  }

  mcpReconnect(tid: number, mcp_server: string, correlation_id: string) {
    return this.send({
      type: "mcp_reconnect",
      tid,
      mcp_server,
      correlation_id,
    });
  }

  mcpToggle(
    tid: number,
    mcp_server: string,
    enabled: boolean,
    correlation_id: string,
  ) {
    return this.send({
      type: "mcp_toggle",
      tid,
      mcp_server,
      enabled,
      correlation_id,
    });
  }

  requestTaskSettings(tid: number) {
    this.send({ type: "request_task_settings", tid });
  }

  setTaskType(tid: number, taskType: string, correlation_id: string) {
    this.send({
      type: "set_task_type",
      tid,
      task_type: taskType,
      correlation_id,
    });
  }

  setDraftSelection(
    tid: number,
    {
      entryPoint,
      agent,
      overrides,
    }: { entryPoint?: string; agent?: string; overrides?: TaskOverrides },
    correlation_id: string,
  ) {
    this.send({
      type: "set_draft_selection",
      tid,
      entry_point: entryPoint,
      agent_name: agent,
      selection_overrides: overrides,
      correlation_id,
    });
  }

  setEntryPoint(tid: number, entryPoint: string, correlation_id: string) {
    this.send({
      type: "set_entry_point",
      tid,
      entry_point: entryPoint,
      correlation_id,
    });
  }

  setAgentName(tid: number, agentName: string, correlation_id: string) {
    this.send({
      type: "set_agent_name",
      tid,
      agent_name: agentName,
      correlation_id,
    });
  }

  approveRetry(tid: number, toolName: string, input: unknown) {
    this.send({
      type: "approve_retry",
      tid,
      content: {
        tool_name: toolName,
        input: input as DeniedCall["input"],
      } satisfies DeniedCall,
    });
  }

  sendNow(tid: number, item_id: string, correlation_id: string) {
    return this.send({
      type: "send_now",
      tid,
      item_id,
      correlation_id,
    } satisfies SendNowRequest);
  }

  unsendMessage(tid: number, nonce: string) {
    return this.send({ type: "unsend_message", tid, correlation_id: nonce });
  }

  backgroundToolCall(tid: number, toolUseId: string) {
    this.send({
      type: "background_tool_call",
      tid,
      tool_use_id: toolUseId,
    });
  }

  compactTask(tid: number, instructions?: WsMessage["instructions"]) {
    this.send({ type: "compact_task", tid, instructions });
  }

  sendInterrupt(tid: number) {
    this.send({ type: "interrupt", tid });
  }

  sendKill(tid: number, scope: NonNullable<WsMessage["scope"]>) {
    this.send({ type: "kill", tid, scope });
  }

  setPaused(tid: number, paused: boolean) {
    this.send({ type: paused ? "pause" : "unpause", tid });
  }

  checkConditionWait(tid: number) {
    this.send({ type: "check_condition_wait", tid });
  }

  sendCloseStdin(tid: number) {
    this.send({ type: "close_stdin", tid });
  }

  resumeTask(tid: number, correlation_id: string) {
    return this.send({ type: "resume", tid, correlation_id });
  }

  promoteTask(tid: number, workspace: string) {
    this.send({ type: "promote_task", tid, workspace });
  }

  createTask(
    workspace?: string,
    projectPath?: string,
    entryPoint?: string,
    draft?: string,
    agentName?: string,
    correlationId?: string,
  ) {
    this.send({
      type: "create_task",
      workspace: workspace ?? "",
      project_path: projectPath ?? "",
      entry_point: entryPoint ?? "",
      draft,
      agent_name: agentName,
      correlation_id: correlationId ?? "",
    });
  }

  requestHistory(
    tid: number,
    workspace: string,
    maxEvents: number,
    startBefore: number,
    resume?: RequestHistory["resume"],
  ): boolean {
    const request: RequestHistory = {
      type: "request_history",
      tid,
      workspace,
      ...(maxEvents !== 0 && { max_events: maxEvents }),
      ...(startBefore !== 0 && { start_before: startBefore }),
      ...(resume !== undefined && { resume }),
    };
    return this.send(request);
  }

  unsubscribeHistory(tid: number) {
    return this.send({ type: "unsubscribe_history", tid });
  }

  locateQuestionEvent(
    tid: number,
    event: QuestionEventRef,
    correlation_id: string,
  ) {
    const request: LocateQuestionEventRequest = {
      type: "locate_question_event",
      tid,
      event,
      correlation_id,
    };
    return this.send(request);
  }

  forkTask(tid: number, anchor: string) {
    this.send({ type: "fork_task", tid, anchor });
  }

  undoTask(
    tid: number,
    anchor: string,
    dryRun: boolean,
    revertConversation?: boolean,
    revertFiles?: boolean,
    expectedScope?: string,
    correlationId?: string,
  ) {
    this.send({
      type: "undo_task",
      tid,
      anchor,
      dry_run: dryRun,
      correlation_id: correlationId,
      revert_conversation: revertConversation ?? true,
      revert_files: revertFiles ?? true,
      expected_scope: expectedScope,
    });
  }

  dismissAttention(tid: number) {
    this.send({ type: "dismiss_attention", tid });
  }

  setArchived(tid: number, archived: boolean) {
    this.send({ type: "set_archived", tid, content: String(archived) });
  }

  removeDraftImages(tid: number, ids: string[]) {
    const request: RemoveDraftImagesRequest = {
      type: "remove_draft_images",
      tid,
      ids,
    };
    return this.send(request);
  }

  deleteTask(tid: number) {
    this.send({ type: "delete_task", tid });
  }

  setAskUserDraft(
    tid: number,
    toolUseId: string,
    draft: AskUserQuestionDraft,
    correlationId: string,
  ) {
    const request: SetAskUserDraftRequest = {
      type: "set_ask_user_draft",
      tid,
      tool_use_id: toolUseId,
      draft,
      correlation_id: correlationId,
    };
    return this.send(request);
  }

  sendAgentDialogResponse(response: AgentDialogResponseRequest) {
    return this.send(response);
  }

  setAgentDialogDraft(
    tid: number,
    dialogId: string,
    draft: SetAgentDialogDraftRequest["draft"],
    correlationId: string,
  ) {
    const request: SetAgentDialogDraftRequest = {
      type: "set_agent_dialog_draft",
      tid,
      dialog_id: dialogId,
      draft,
      correlation_id: correlationId,
    };
    return this.send(request);
  }

  sendAgentDialogCancelTimeout(tid: number, dialogId: string) {
    this.send({
      type: "agent_dialog_cancel_timeout",
      tid,
      dialog_id: dialogId,
    });
  }

  sendAskUserResponse(
    tid: number,
    toolUseId: string,
    content: string,
    correlationId: string,
  ) {
    return this.send({
      type: "ask_user_response",
      tid,
      tool_use_id: toolUseId,
      content,
      correlation_id: correlationId,
    });
  }

  setPermissionDraft(
    tid: number,
    toolUseId: string,
    draft: PermissionPromptDraft,
    correlationId: string,
  ) {
    const request: SetPermissionDraftRequest = {
      type: "set_permission_draft",
      tid,
      tool_use_id: toolUseId,
      draft,
      correlation_id: correlationId,
    };
    return this.send(request);
  }

  sendPermissionPromptCancelTimeout(tid: number, toolUseId: string) {
    this.send({
      type: "permission_prompt_cancel_timeout",
      tid,
      tool_use_id: toolUseId,
    });
  }

  sendPermissionPromptResponse(
    tid: number,
    toolUseId: string,
    content: string,
    correlationId: string,
  ) {
    return this.send({
      type: "permission_prompt_response",
      tid,
      tool_use_id: toolUseId,
      content,
      correlation_id: correlationId,
    });
  }

  editMessage(tid: number, anchor: string, content: string) {
    this.send({ type: "edit_message", tid, anchor, content });
  }

  editRawEvent(tid: number, seq: number, content: string) {
    this.send({ type: "edit_raw_event", tid, seq, content });
  }

  requestTaskTypes(workspace: string, projectPath: string) {
    this.send({
      type: "request_task_types",
      workspace,
      project_path: projectPath,
    });
  }

  refreshWorkspaces() {
    this.send({ type: "refresh_workspaces" });
  }

  private scheduleServerProbe(isCurrent: () => boolean) {
    if (this.reconnectTimer || !isCurrent()) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!isCurrent()) return;
      void fetch(serverEndpoints.authStatus, { cache: "no-store" })
        .catch(() => null)
        .then((response) => {
          if (!isCurrent()) return;
          if (response?.status === 401) {
            // The server answered, so it is not unreachable, and nothing retries.
            this.setStage("connecting");
            this.onSessionEnded?.();
          } else if (response?.ok) {
            this.setStage("opening");
            this.connect();
          } else {
            this.setStage("unreachable");
            this.scheduleServerProbe(isCurrent);
          }
        });
    }, this.probeDelay);
    this.probeDelay = nextReconnectProbeDelay(this.probeDelay);
  }

  private cancelDelayCheck() {
    clearTimeout(this.delayCheckTimer);
    this.delayCheckTimer = undefined;
  }

  private setStage(stage: ConnectionStage) {
    if (!this.wait || this.wait.stage === stage) return;
    this.wait = { ...this.wait, stage };
    this.onWaitChange?.(this.wait);
  }

  disconnect() {
    this.disposed = true;
    this.cancelDelayCheck();
    clearTimeout(this.catalogReadTimer);
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    this.teardownRawFrameGate?.();
    this.ws?.close();
  }
}
