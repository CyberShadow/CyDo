import type { RequestHistory, SetDraftRequest } from "./generated/protocol";
import type { AgnosticEvent, ControlMessage, ContentBlock } from "./protocol";

function isHistoryOperationsMessage(raw: Record<string, unknown>): boolean {
  if (
    typeof raw.tid !== "number" ||
    typeof raw.history_operations !== "object" ||
    raw.history_operations === null
  )
    return false;
  const operations = raw.history_operations as Record<string, unknown>;
  const { edit_message, edit_raw_event } = operations;
  if (
    (edit_message !== undefined && typeof edit_message !== "boolean") ||
    (edit_raw_event !== undefined && typeof edit_raw_event !== "boolean")
  )
    return false;
  return ["fork", "undo"].every((operation) => {
    const kinds = operations[operation];
    return (
      typeof kinds === "object" &&
      kinds !== null &&
      Object.entries(kinds).every(
        ([kind, mechanism]) =>
          (kind === "user" ||
            kind === "first_user" ||
            kind === "provisional_user" ||
            kind === "agent_turn") &&
          (mechanism === "jsonl" ||
            mechanism === "codex_native" ||
            mechanism === "claude_native"),
      )
    );
  });
}

// This module holds stateful class instances that can't be hot-replaced.
// Force a full page reload when it changes.
if (import.meta.hot) import.meta.hot.invalidate();

export type ConnectionStatus = "connecting" | "connected" | "disconnected";

export type DraftSaveTrigger =
  | "mount"
  | "registration"
  | "edit"
  | "blur"
  | "pagehide"
  | "unmount"
  | "submit-clear"
  | "controlled-edit"
  | "controlled-task-created"
  | "controlled-pagehide"
  | "controlled-teardown"
  | "controlled-clear"
  | "recovery"
  | "recovery-replay";

export class Connection {
  constructor(private readonly frontendBuildId = "") {}

  private status: ConnectionStatus = "connecting";
  private ws: WebSocket | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private disposed = false;
  private socketGeneration = 0;
  private teardownRawFrameGate: (() => void) | null = null;

  onTaskMessage:
    | ((tid: number, event: AgnosticEvent, seq?: number, ts?: number) => void)
    | null = null;
  onHistoryBoundaryReplaced:
    | ((tid: number, event: AgnosticEvent, seq: number, ts?: number) => void)
    | null = null;
  onUnconfirmedUserMessage:
    | ((
        tid: number,
        msg: AgnosticEvent,
        browserNonce?: string,
        nativeUuid?: string,
      ) => void)
    | null = null;
  onAgentAck: ((tid: number, nonce: string) => void) | null = null;
  onControlMessage: ((msg: ControlMessage) => void) | null = null;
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

  connect() {
    this.teardownRawFrameGate?.();
    this.teardownRawFrameGate = null;
    const generation = ++this.socketGeneration;

    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const buildQuery = this.frontendBuildId
      ? `?build_id=${encodeURIComponent(this.frontendBuildId)}`
      : "";
    const ws = new WebSocket(`${proto}//${location.host}/ws${buildQuery}`);
    this.ws = ws;
    ws.binaryType = "arraybuffer";

    type RawFrame = string | ArrayBuffer;
    let firstTaskListSeen = false;
    let gatePaused = false;
    let queuedFrames: RawFrame[] = [];
    let firstAnimationFrame: number | null = null;
    let secondAnimationFrame: number | null = null;
    let acceptingRawFrames = true;
    const isCurrent = () =>
      !this.disposed && this.socketGeneration === generation && this.ws === ws;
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

    const dispatchFrame = (data: RawFrame) => {
      let text = "";
      let armedGate = false;
      try {
        text = typeof data === "string" ? data : new TextDecoder().decode(data);
        const raw = JSON.parse(text) as Record<string, unknown>;
        if (raw.type === "tasks_list") {
          if (typeof raw.complete !== "boolean" || !Array.isArray(raw.tasks))
            throw new Error("Invalid tasks list message");
          if (!firstTaskListSeen) {
            firstTaskListSeen = true;
            if (!document.hidden) {
              gatePaused = true;
              armedGate = true;
              scheduleGateRelease();
            }
          }
          this.onControlMessage?.(raw as unknown as ControlMessage);
        } else if (raw.type === "task_history_boundary_replaced") {
          if (
            typeof raw.tid !== "number" ||
            typeof raw.seq !== "number" ||
            !raw.event
          )
            throw new Error("Invalid task replacement envelope");
          this.onHistoryBoundaryReplaced?.(
            raw.tid,
            raw.event as AgnosticEvent,
            raw.seq,
            typeof raw.ts === "number" && raw.ts !== 0 ? raw.ts : undefined,
          );
        } else if (raw.type === "history_operations") {
          if (!isHistoryOperationsMessage(raw))
            throw new Error("Invalid history operations message");
          this.onControlMessage?.(raw as unknown as ControlMessage);
        } else if (
          raw.type === "task_created" ||
          raw.type === "task_updated" ||
          raw.type === "task_reload" ||
          raw.type === "title_update" ||
          raw.type === "task_history_start" ||
          raw.type === "task_history_end" ||
          raw.type === "workspaces_list" ||
          raw.type === "task_types_list" ||
          raw.type === "project_task_types_list" ||
          raw.type === "agents_list" ||
          raw.type === "cydo/submission_rejected" ||
          raw.type === "error" ||
          raw.type === "undo_preview" ||
          raw.type === "undo_result" ||
          raw.type === "suggestions_update" ||
          raw.type === "ask_user_question" ||
          raw.type === "permission_prompt" ||
          raw.type === "draft_updated" ||
          raw.type === "server_status" ||
          raw.type === "task_deleted" ||
          raw.type === "notices_list" ||
          raw.type === "agent_usage" ||
          raw.type === "focus_hint" ||
          raw.type === "scan_status"
        ) {
          this.onControlMessage?.(raw as unknown as ControlMessage);
        } else if ("tid" in raw && typeof raw.tid === "number") {
          if ("unconfirmedUserEvent" in raw) {
            const browserNonce =
              typeof raw.browser_nonce === "string"
                ? raw.browser_nonce
                : undefined;
            this.onUnconfirmedUserMessage?.(
              raw.tid,
              raw.unconfirmedUserEvent as AgnosticEvent,
              browserNonce,
              typeof raw.native_uuid === "string" ? raw.native_uuid : undefined,
            );
          } else if (
            "agentAck" in raw &&
            typeof raw.agentAck === "string" &&
            raw.agentAck
          ) {
            this.onAgentAck?.(raw.tid, raw.agentAck);
          } else if ("event" in raw) {
            const event = raw.event as AgnosticEvent;
            const seq = typeof raw.seq === "number" ? raw.seq : undefined;
            const ts =
              typeof raw.ts === "number" && raw.ts !== 0 ? raw.ts : undefined;
            this.onTaskMessage?.(raw.tid, event, seq, ts);
          } else {
            this.reportClientError(
              `Invalid task envelope for task ${raw.tid}: missing event payload`,
              raw,
            );
          }
        } else {
          const kind = typeof raw.type === "string" ? raw.type : "unknown";
          this.reportClientError(
            `Unknown WebSocket message type: ${kind}`,
            raw,
          );
        }
      } catch (e) {
        if (armedGate) clearPausedGate();
        if (!text)
          text =
            typeof data === "string" ? data : new TextDecoder().decode(data);
        this.reportClientError(
          `Failed to parse WebSocket message: ${this.summarizePayload(text)}`,
          e,
        );
      }
    };

    ws.onopen = () => {
      if (!isCurrent()) return;
      this.status = "connected";
      this.onStatusChange?.(this.status);
    };

    ws.onclose = async () => {
      teardownRawFrameGate();
      if (!isCurrent()) return;
      if (this.status === "connected") {
        this.status = "disconnected";
        this.onStatusChange?.(this.status);
      }
      const status = await fetch("/auth/status", { cache: "no-store" })
        .then((response) => response.status)
        .catch(() => null);
      if (!isCurrent()) return;
      if (status === 401) this.onSessionEnded?.();
      else this.scheduleReconnect();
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

  private send(data: string): boolean {
    if (this.ws?.readyState === WebSocket.OPEN) {
      this.ws.send(data);
      return true;
    }
    return false;
  }

  sendMessage(tid: number, content: ContentBlock[], nonce: string) {
    this.send(
      JSON.stringify({
        type: "message",
        tid,
        content,
        correlation_id: nonce,
      }),
    );
  }

  setTaskTitle(tid: number, title: string) {
    this.send(JSON.stringify({ type: "set_task_title", tid, title }));
  }

  setTaskType(tid: number, taskType: string) {
    this.send(
      JSON.stringify({ type: "set_task_type", tid, task_type: taskType }),
    );
  }

  setEntryPoint(tid: number, entryPoint: string) {
    this.send(
      JSON.stringify({ type: "set_entry_point", tid, entry_point: entryPoint }),
    );
  }

  setAgentName(tid: number, agentName: string) {
    this.send(
      JSON.stringify({ type: "set_agent_name", tid, agent_name: agentName }),
    );
  }

  approveRetry(tid: number, toolName: string, input: unknown) {
    this.send(
      JSON.stringify({
        type: "approve_retry",
        tid,
        content: { tool_name: toolName, input },
      }),
    );
  }

  unsendMessage(tid: number, nonce: string) {
    this.send(
      JSON.stringify({ type: "unsend_message", tid, correlation_id: nonce }),
    );
  }

  backgroundToolCall(tid: number, toolUseId: string) {
    this.send(
      JSON.stringify({
        type: "background_tool_call",
        tid,
        tool_use_id: toolUseId,
      }),
    );
  }

  sendInterrupt(tid: number) {
    this.send(JSON.stringify({ type: "interrupt", tid }));
  }

  sendStop(tid: number) {
    this.send(JSON.stringify({ type: "stop", tid }));
  }

  sendCloseStdin(tid: number) {
    this.send(JSON.stringify({ type: "close_stdin", tid }));
  }

  resumeTask(tid: number) {
    this.send(JSON.stringify({ type: "resume", tid }));
  }

  promoteTask(tid: number, workspace: string) {
    this.send(JSON.stringify({ type: "promote_task", tid, workspace }));
  }

  createTask(
    workspace?: string,
    projectPath?: string,
    entryPoint?: string,
    content?: ContentBlock[],
    agentName?: string,
    correlationId?: string,
  ) {
    this.send(
      JSON.stringify({
        type: "create_task",
        workspace: workspace ?? "",
        project_path: projectPath ?? "",
        entry_point: entryPoint ?? "",
        content: content ?? [],
        agent_name: agentName ?? "",
        correlation_id: correlationId ?? "",
      }),
    );
  }

  requestHistory(tid: number, workspace: string): boolean {
    const request: RequestHistory = { type: "request_history", tid, workspace };
    return this.send(JSON.stringify(request));
  }

  forkTask(tid: number, anchor: string) {
    this.send(JSON.stringify({ type: "fork_task", tid, anchor }));
  }

  undoTask(
    tid: number,
    anchor: string,
    dryRun: boolean,
    revertConversation?: boolean,
    revertFiles?: boolean,
    expectedNumTurns?: number,
    correlationId?: string,
  ) {
    this.send(
      JSON.stringify({
        type: "undo_task",
        tid,
        anchor,
        dry_run: dryRun,
        correlation_id: correlationId,
        revert_conversation: revertConversation ?? true,
        revert_files: revertFiles ?? true,
        ...(expectedNumTurns !== undefined
          ? { expected_num_turns: expectedNumTurns }
          : {}),
      }),
    );
  }

  dismissAttention(tid: number) {
    this.send(JSON.stringify({ type: "dismiss_attention", tid }));
  }

  setArchived(tid: number, archived: boolean) {
    this.send(
      JSON.stringify({ type: "set_archived", tid, content: String(archived) }),
    );
  }

  saveDraft(
    tid: number,
    draft: string,
    trigger: DraftSaveTrigger,
    correlation_id?: string,
  ) {
    const request: SetDraftRequest = {
      type: "set_draft",
      tid,
      content: draft,
      correlation_id,
      trigger,
    };
    return this.send(JSON.stringify(request));
  }

  deleteTask(tid: number) {
    this.send(JSON.stringify({ type: "delete_task", tid }));
  }

  sendAskUserResponse(tid: number, content: string) {
    this.send(JSON.stringify({ type: "ask_user_response", tid, content }));
  }

  sendPermissionPromptCancelTimeout(tid: number, toolUseId: string) {
    this.send(
      JSON.stringify({
        type: "permission_prompt_cancel_timeout",
        tid,
        tool_use_id: toolUseId,
      }),
    );
  }

  sendPermissionPromptResponse(
    tid: number,
    toolUseId: string,
    content: string,
  ) {
    this.send(
      JSON.stringify({
        type: "permission_prompt_response",
        tid,
        tool_use_id: toolUseId,
        content,
      }),
    );
  }

  editMessage(tid: number, anchor: string, content: string) {
    this.send(JSON.stringify({ type: "edit_message", tid, anchor, content }));
  }

  sendSuggestionFeedback(tid: number, traceId: string, note: string) {
    this.send(
      JSON.stringify({
        type: "suggestion_feedback",
        tid,
        trace_id: traceId,
        note,
      }),
    );
  }

  editRawEvent(tid: number, seq: number, content: string) {
    this.send(JSON.stringify({ type: "edit_raw_event", tid, seq, content }));
  }

  requestTaskTypes(projectPath: string) {
    this.send(
      JSON.stringify({ type: "request_task_types", project_path: projectPath }),
    );
  }

  refreshWorkspaces() {
    this.send(JSON.stringify({ type: "refresh_workspaces" }));
  }

  private scheduleReconnect() {
    if (this.reconnectTimer || this.disposed) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.connect();
    }, 2000);
  }

  disconnect() {
    this.disposed = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    this.teardownRawFrameGate?.();
    this.ws?.close();
  }
}
