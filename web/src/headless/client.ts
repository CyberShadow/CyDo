import { dispatchServerFrame } from "../frameDispatch";
import type { AgnosticEvent, ControlMessage } from "../protocol";
import { canonicalUserTextFromDisplayMessage } from "../userText";
import type { DisplayMessage, TaskState } from "../types";
import { toolIs } from "../toolIdentity";
import { HistoryRequests } from "./historyRequests";
import { TaskModel } from "./taskModel";

type ReceivedFrame = { tid: number; event: AgnosticEvent } | ControlMessage;

export class HarnessClient {
  private readonly model = new TaskModel();
  readonly tasks = this.model.tasks;
  private readonly received: ReceivedFrame[] = [];
  readonly frames: readonly ReceivedFrame[] = this.received;
  private readonly historyRequests = new HistoryRequests((tid) => {
    this.send({ type: "request_history", tid });
  });
  private readonly createdTasks = new Map<string, number>();
  private failure?: Error;
  private ready = false;
  private readonly socket = new WebSocket("ws://127.0.0.1:3940/ws");

  constructor() {
    this.socket.binaryType = "arraybuffer";
    this.socket.onclose = () => {
      this.failure ??= new Error("WebSocket closed");
    };
    this.socket.onerror = () => {
      this.failure ??= new Error("WebSocket error");
    };
    this.socket.onmessage = ({ data }: MessageEvent<string | ArrayBuffer>) => {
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
          onUnconfirmedUserMessage: null,
          onAgentAck: null,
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
    switch (msg.type) {
      case "tasks_list":
        msg.tasks.forEach((task) => {
          this.model.snapshot(task);
        });
        this.ready ||= msg.complete;
        break;
      case "task_created":
        this.model.create(msg.tid, msg.parent_tid, msg.relation_type);
        if (msg.correlation_id)
          this.createdTasks.set(msg.correlation_id, msg.tid);
        this.historyRequests.subscribe(msg.tid);
        break;
      case "task_updated": {
        this.model.snapshot(msg.task);
        if (msg.task.parent_tid !== undefined)
          this.historyRequests.subscribe(msg.task.tid);
        break;
      }
      case "task_reload":
        this.historyRequests.reload(msg.tid);
        break;
      case "task_history_start":
        this.historyRequests.start(msg.tid);
        this.model.startHistory(msg.tid, msg.total);
        break;
      case "task_history_end":
        this.historyRequests.complete(msg.tid, () => {
          this.model.endHistory(msg.tid);
        });
        break;
      case "error":
        throw new Error(JSON.stringify(msg));
    }
  }

  async waitFor<T>(
    label: string | (() => string),
    find: () => T | undefined | false,
    timeoutMs = 540_000,
  ): Promise<T> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      this.assertHealthy();
      const result = find();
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
    const task = this.tasks.get(tid);
    if (!task) return [];
    const messages = after
      ? task.messages.slice(task.messages.indexOf(after) + 1)
      : task.messages;
    return messages.flatMap((message) =>
      message.type === "assistant" && !message.parentToolUseId
        ? (message.blockIds ?? []).flatMap((id) => {
            const block = task.blocks.get(id);
            return block?.type === "text" || block?.type === "command_output"
              ? [block.text]
              : [];
          })
        : [],
    );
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
    if (this.socket.readyState !== WebSocket.OPEN)
      throw new Error("WebSocket is not open");
    this.socket.send(JSON.stringify(frame));
  }

  async waitForTaskList() {
    await this.waitFor("initial tasks list", () => this.ready);
  }

  unknownAgentData(): string[] {
    return this.model.unknownAgentData();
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

  stopTask(tid: number) {
    this.send({ type: "stop", tid });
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

  reloadHistory(tid: number, timeoutMs?: number) {
    let snapshot: TaskState | undefined;
    this.historyRequests.reload(tid, () => {
      snapshot = structuredClone(this.tasks.get(tid)!);
    });
    return this.waitFor(
      `history reload for tid ${tid}`,
      () => snapshot,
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

  close() {
    this.socket.close();
  }
}
