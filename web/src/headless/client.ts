import { dispatchServerFrame } from "../frameDispatch";
import type { ControlMessage } from "../protocol";
import { TaskModel } from "./taskModel";

export class HarnessClient {
  private readonly model = new TaskModel();
  readonly tasks = this.model.tasks;
  private readonly historyRequests = new Map<number, "pending" | "complete">();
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
            this.control(msg);
          },
          onTaskMessage: (tid, event, seq, ts) => {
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
        this.model.create(msg.tid, msg.parent_tid);
        if (msg.correlation_id)
          this.createdTasks.set(msg.correlation_id, msg.tid);
        this.requestHistory(msg.tid);
        break;
      case "task_updated": {
        this.model.snapshot(msg.task);
        if (msg.task.parent_tid !== undefined)
          this.requestHistory(msg.task.tid);
        break;
      }
      case "task_history_start":
        this.model.startHistory(msg.tid, msg.total);
        break;
      case "task_history_end":
        if (this.historyRequests.get(msg.tid) !== "pending")
          throw new Error(`Unexpected history end for tid ${msg.tid}`);
        this.model.endHistory(msg.tid);
        this.historyRequests.set(msg.tid, "complete");
        break;
      case "error":
        throw new Error(JSON.stringify(msg));
    }
  }

  async waitFor<T>(
    label: string | (() => string),
    find: () => T | undefined | false,
  ): Promise<T> {
    const deadline = Date.now() + 540_000;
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

  async createTask(agentName: string, text: string) {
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
    const tid = await this.waitFor("task_created", () =>
      this.createdTasks.get(correlation_id),
    );
    this.createdTasks.delete(correlation_id);
    return tid;
  }

  private requestHistory(tid: number) {
    if (this.historyRequests.has(tid)) return;
    this.send({ type: "request_history", tid });
    this.historyRequests.set(tid, "pending");
  }

  async waitForHistory() {
    const pending = () =>
      [...this.historyRequests]
        .filter(([, state]) => state === "pending")
        .map(([tid]) => tid);
    await this.waitFor(
      () => `history requests for tids ${pending().join(", ")}`,
      () => pending().length === 0,
    );
  }

  assertHealthy() {
    if (this.failure) throw this.failure;
  }

  close() {
    this.socket.close();
  }
}
