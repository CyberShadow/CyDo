import { all, renderTaskPane } from "./render";
import { dispatchServerFrame } from "../frameDispatch";
import type { AgnosticEvent, ControlMessage } from "../protocol";
import { canonicalUserTextFromDisplayMessage } from "../userText";
import type { DisplayMessage, TaskState } from "../types";
import { normalizeParentTid } from "../taskFrames";
import { toolIs } from "../toolIdentity";
import { HistoryRequests } from "./historyRequests";
import { TaskModel } from "./taskModel";

type ReceivedFrame = { tid: number; event: AgnosticEvent } | ControlMessage;

export class HarnessClient {
  private model = new TaskModel();
  private readonly priorDiagnostics = new Set<string>();

  get connected() {
    return this.socket?.readyState === WebSocket.OPEN;
  }

  get devMode() {
    return this.model.devMode;
  }

  get draftStore() {
    return this.model.draftStore;
  }

  get tasks() {
    return this.model.tasks;
  }
  private readonly received: ReceivedFrame[] = [];
  readonly frames: readonly ReceivedFrame[] = this.received;
  private historyRequests = this.createHistoryRequests();
  private readonly createdTasks = new Map<string, number>();
  private failure?: Error;
  private ready = false;
  private socket: WebSocket | undefined;

  constructor() {
    this.connect();
  }

  private createHistoryRequests() {
    return new HistoryRequests((tid, serverReload) => {
      this.send({ type: "request_history", tid });
      if (serverReload) this.model.requestHistory(tid);
    });
  }

  private connect() {
    const socket = new WebSocket("ws://127.0.0.1:3940/ws");
    this.socket = socket;
    socket.binaryType = "arraybuffer";
    socket.onclose = () => {
      this.failure ??= new Error("WebSocket closed");
    };
    socket.onerror = () => {
      this.failure ??= new Error("WebSocket error");
    };
    socket.onmessage = ({ data }: MessageEvent<string | ArrayBuffer>) => {
      try {
        const raw = JSON.parse(
          typeof data === "string" ? data : new TextDecoder().decode(data),
        ) as Record<string, unknown>;
        dispatchServerFrame(raw, {
          onControlMessage: (msg) => {
            this.received.push(msg);
            this.control(msg);
          },
          onTaskMessage: (tid, event, seq, ts) => {
            this.received.push({ tid, event });
            this.model.applyEvent(tid, event, seq, ts);
          },
          onHistoryBoundaryReplaced: (tid, event, seq) => {
            this.model.replaceBoundary(tid, event, seq);
          },
          onUnconfirmedUserMessage: (tid, event, correlationId, nativeUuid) => {
            this.model.applyUnconfirmed(tid, event, correlationId, nativeUuid);
          },
          onAgentAck: (tid, nonce) => {
            this.model.applyAgentAck(tid, nonce);
          },
          reportClientError: (message) => {
            throw new Error(message);
          },
        });
      } catch (error) {
        this.failure ??=
          error instanceof Error ? error : new Error(String(error));
      }
    };
  }

  private control(msg: ControlMessage) {
    if (msg.type === "task_history_end") {
      this.historyRequests.complete(msg.tid, () => {
        this.model.applyControl(msg);
      });
      return;
    }
    if (msg.type === "task_history_start") this.historyRequests.start(msg.tid);
    this.model.applyControl(msg);
    switch (msg.type) {
      case "tasks_list":
        this.ready ||= msg.complete;
        break;
      case "task_created":
        if (msg.correlation_id)
          this.createdTasks.set(msg.correlation_id, msg.tid);
        this.historyRequests.subscribe(msg.tid);
        break;
      case "task_updated":
        if (normalizeParentTid(msg.task.parent_tid) !== undefined)
          this.historyRequests.subscribe(msg.task.tid);
        break;
      case "task_deleted":
        this.historyRequests.removeTask(msg.tid);
        break;
      case "task_reload":
        if (this.tasks.has(msg.tid))
          this.historyRequests.reloadSubscribed(msg.tid);
        break;
    }
  }

  async waitFor<T>(
    label: string | (() => string),
    find: () => T | undefined | false | Promise<T | undefined | false>,
    timeoutMs = 540_000,
  ): Promise<T> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      this.assertHealthy();
      const sample = find();
      const result = sample instanceof Promise ? await sample : sample;
      if (result !== undefined && result !== false) return result;
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    throw new Error(
      `Timed out waiting for ${typeof label === "string" ? label : label()}`,
    );
  }

  /** Mirror an unqualified Playwright toBeVisible locator's strictness. */
  waitForOne<T>(label: string, find: () => T[], timeoutMs?: number) {
    return this.waitFor(
      label,
      () => {
        const matches = find();
        if (matches.length > 1)
          throw new Error(
            `Expected one match for ${label}, found ${matches.length}`,
          );
        return matches[0];
      },
      timeoutMs,
    );
  }

  /** Mirror assistantText: top-level text and command-output blocks in render order. */
  assistantTexts(tid: number, after?: DisplayMessage) {
    if (!this.tasks.has(tid)) return [];
    const pane = renderTaskPane(this, tid);
    const selector = '[data-testid="assistant-text"]';
    if (!after) return all(pane, selector).map((node) => node.textContent);

    const rows = all(pane, ".message-wrapper[id]");
    const start = rows.findIndex((row) => row.id === `msg-${after.id}`);
    if (start < 0)
      throw new Error(`Missing rendered message ${after.id} in task ${tid}`);
    return rows
      .slice(start + 1)
      .flatMap((row) => all(row, selector))
      .map((node) => node.textContent);
  }

  waitForAssistantText(tid: number, text: string) {
    return this.waitForOne(`task ${tid} assistant text ${text}`, () =>
      this.assistantTexts(tid).filter((value) => value.includes(text)),
    );
  }

  /** Mirror .message.assistant-message, a superset including nested messages. */
  assistantMessageCount(tid: number) {
    return (
      this.tasks
        .get(tid)
        ?.messages.filter((message) => message.type === "assistant").length ?? 0
    );
  }

  /** Mirror .system-user-message hasText, including both the label and canonical body. */
  systemMessages(target: number | TaskState, text: string) {
    const task = typeof target === "number" ? this.tasks.get(target) : target;
    return (
      task?.messages.filter(
        (message) =>
          message.type === "user" &&
          message.cydoMeta &&
          (message.cydoMeta.label.includes(text) ||
            canonicalUserTextFromDisplayMessage(message).includes(text)),
      ) ?? []
    );
  }

  waitForTurnIdle(
    tid: number,
    timeoutMs: number,
    match: (task: TaskState) => boolean = () => true,
  ) {
    return this.waitFor(
      `task ${tid} finishes its turn`,
      () => {
        const task = this.tasks.get(tid);
        return task !== undefined && !task.isProcessing && match(task);
      },
      timeoutMs,
    );
  }

  private send(frame: Record<string, unknown>) {
    if (this.socket?.readyState !== WebSocket.OPEN)
      throw new Error("WebSocket is not open");
    this.socket.send(JSON.stringify(frame));
  }

  async waitForTaskList() {
    await this.waitFor("initial tasks list", () => this.ready);
  }

  unknownAgentData(): string[] {
    return [
      ...new Set([...this.priorDiagnostics, ...this.model.unknownAgentData()]),
    ];
  }

  async createTask(agentName: string, text: string, timeoutMs?: number) {
    const correlation_id = crypto.randomUUID();
    this.send({
      type: "create_task",
      workspace: "local",
      project_path: "/tmp/cydo-test-workspace",
      entry_point: "agentic",
      agent_name: agentName,
      content: [{ type: "text", text }],
      correlation_id,
    });
    const tid = await this.waitFor(
      "task_created",
      () => this.createdTasks.get(correlation_id),
      timeoutMs,
    );
    this.createdTasks.delete(correlation_id);
    return tid;
  }

  sendMessage(tid: number, text: string) {
    this.send({
      type: "message",
      tid,
      content: [{ type: "text", text }],
      correlation_id: crypto.randomUUID(),
    });
  }

  saveDraft(tid: number, draft: string) {
    this.send({ type: "set_draft", tid, content: draft });
  }

  stopTask(tid: number) {
    this.send({ type: "stop", tid });
  }

  resumeTask(tid: number) {
    this.send({ type: "resume", tid });
  }

  childTids(parentTid: number, relationType: string) {
    return this.model.childTids(parentTid, relationType);
  }

  toolBlocks(tid: number, ...tools: string[]) {
    return [...(this.tasks.get(tid)?.blocks.values() ?? [])].filter(
      (block) =>
        block.type === "tool_use" &&
        block.name !== undefined &&
        toolIs(block.name, block.driver, block.toolServer, ...tools),
    );
  }

  /** Mirror a .tool-call matching the command text for the specified task. */
  shellCommands(tid: number, command: string) {
    return this.toolBlocks(
      tid,
      "claude/Bash",
      "copilot/bash",
      "codex/commandExecution",
      "codex/local_shell_call",
      "codex/exec_command",
      "cydo:Bash",
    ).filter(({ input }) => {
      if (typeof input !== "object" || input === null) return false;
      const { command: nativeCommand, cmd } = input as Record<string, unknown>;
      const text = nativeCommand ?? cmd;
      return typeof text === "string" && text.includes(command);
    });
  }

  async reloadHistory(tid: number, timeoutMs?: number) {
    const task = this.tasks.get(tid);
    if (!task)
      throw new Error(`Cannot request history for unknown task ${tid}`);
    let snapshot: TaskState | undefined;
    let sent = false;
    return this.waitFor(
      `history reload for tid ${tid}`,
      () => {
        if (this.tasks.get(tid)?.uuid !== task.uuid)
          throw new Error(`Cannot reload history: task ${tid} was deleted`);
        if (!sent) {
          sent = this.historyRequests.tryExplicitReload(tid, () => {
            snapshot = structuredClone(this.tasks.get(tid)!);
          });
        }
        return snapshot;
      },
      timeoutMs,
    );
  }

  async waitForHistory() {
    await this.waitFor(
      () =>
        `history requests for tids ${this.historyRequests.pendingTids().join(", ")}`,
      () => this.historyRequests.pendingTids().length === 0,
    );
  }

  assertHealthy() {
    if (this.failure) throw this.failure;
  }

  disconnect() {
    this.assertHealthy();
    for (const diagnostic of this.model.unknownAgentData())
      this.priorDiagnostics.add(diagnostic);
    this.model = new TaskModel();
    this.historyRequests = this.createHistoryRequests();
    this.createdTasks.clear();
    this.ready = false;
    this.close();
  }

  async reconnect() {
    if (this.socket) throw new Error("WebSocket is already connected");
    this.connect();
    await this.waitForTaskList();
  }

  close() {
    const socket = this.socket;
    if (!socket) return;
    socket.onclose = null;
    socket.onerror = null;
    socket.onmessage = null;
    socket.close();
    this.socket = undefined;
  }
}
