import { historyReferenceTargets } from "./historyReferenceTargets";
import { PROTOCOL_FINGERPRINT, type AskData } from "./generated/protocol";
import type {
  HistoryOperations,
  HistoryOperationKinds,
} from "./generated/protocol";
import type {
  AgnosticEvent,
  ControlMessage,
  SequencedUserReceipt,
  TaskEventSeqEnvelope,
} from "./protocol";

const controlMessageTypes = {
  task_created: true,
  task_updated: true,
  task_catalog_updated: true,
  task_details: true,
  task_prompts: true,
  task_settings: true,
  task_write_result: true,
  task_reload: true,
  title_update: true,
  task_history_start: true,
  task_history_resume: true,
  task_history_end: true,
  question_event_location: true,
  task_state: true,
  task_mcp_status: true,
  task_disk_usage: true,
  task_status_file: true,
  workspaces_list: true,
  task_types_list: true,
  project_task_types_list: true,
  agents_list: true,
  error: true,
  undo_preview: true,
  undo_result: true,
  agent_dialog: true,
  ask_user_question: true,
  ask_user_draft_updated: true,
  permission_prompt: true,
  permission_draft_updated: true,
  permission_prompt_timeout_cancelled: true,
  draft_updated: true,
  draft_images_updated: true,
  server_status: true,
  task_deleted: true,
  notices_list: true,
  agent_usage: true,
  focus_hint: true,
  scan_status: true,
  tasks_list: true,
  tasks_resume: true,
  history_operations: true,
} satisfies Record<ControlMessage["type"], true>;

const compactionMechanisms = {
  claude_command: true,
  codex_native: true,
  pi_native: true,
  copilot_native: true,
} satisfies Record<
  NonNullable<HistoryOperations["compact"]>["mechanism"],
  true
>;

const historyOperationMechanisms = {
  user: {
    jsonl: true,
    codex_native: true,
    copilot_native: true,
    opencode_native: true,
    agy_native: true,
    claude_native: true,
  },
  first_user: {
    jsonl: true,
    codex_native: true,
    copilot_native: true,
    opencode_native: true,
    agy_native: true,
    claude_native: true,
  },
  provisional_user: {
    jsonl: true,
    codex_native: true,
    copilot_native: true,
    opencode_native: true,
    agy_native: true,
    claude_native: true,
  },
  agent_turn: {
    jsonl: true,
    codex_native: true,
    copilot_native: true,
    opencode_native: true,
    agy_native: true,
    claude_native: true,
  },
} satisfies {
  [K in keyof HistoryOperationKinds]-?: Record<
    NonNullable<HistoryOperationKinds[K]>,
    true
  >;
};

function isHistoryOperationKind(
  kind: string,
): kind is keyof HistoryOperationKinds {
  return Object.hasOwn(historyOperationMechanisms, kind);
}

function isHistoryOperations(value: unknown): boolean {
  if (typeof value !== "object" || value === null) return false;
  const operations = value as Record<string, unknown>;
  const { edit_message, edit_raw_event, compact } = operations;
  if (
    (edit_message !== undefined && typeof edit_message !== "boolean") ||
    (edit_raw_event !== undefined && typeof edit_raw_event !== "boolean")
  )
    return false;
  if (compact !== undefined) {
    if (
      typeof compact !== "object" ||
      compact === null ||
      Array.isArray(compact)
    )
      return false;
    const { mechanism, instructions, ready } = compact as Record<
      string,
      unknown
    >;
    if (
      typeof mechanism !== "string" ||
      !Object.hasOwn(compactionMechanisms, mechanism) ||
      (instructions !== undefined && typeof instructions !== "boolean") ||
      (ready !== undefined && typeof ready !== "boolean")
    )
      return false;
  }
  return ["fork", "undo"].every((operation) => {
    const kinds = operations[operation];
    return (
      typeof kinds === "object" &&
      kinds !== null &&
      Object.entries(kinds).every(
        ([kind, mechanism]) =>
          isHistoryOperationKind(kind) &&
          typeof mechanism === "string" &&
          Object.hasOwn(historyOperationMechanisms[kind], mechanism),
      )
    );
  });
}

function isMcpStatusSnapshot(value: unknown): boolean {
  if (typeof value !== "object" || value === null) return false;
  const { live, observed_at, servers, source } = value as Record<
    string,
    unknown
  >;
  return (
    typeof live === "boolean" &&
    typeof observed_at === "number" &&
    Array.isArray(servers) &&
    source !== undefined
  );
}

function isTaskStatusFile(value: unknown): boolean {
  if (value === null) return true;
  if (typeof value !== "object") return false;
  const { path, text, problem } = value as Record<string, unknown>;
  return (
    typeof path === "string" &&
    ((typeof text === "string" && problem === null) ||
      (text === null && typeof problem === "string"))
  );
}

function isTaskStateMessage(raw: Record<string, unknown>): boolean {
  const {
    tid,
    session_status,
    session_status_ts,
    permission_mode,
    turn_working_ts,
    ask_user_question,
    permission_prompt,
    agent_dialog,
    history_operations,
    mcp_status,
    status_file,
  } = raw;
  return (
    typeof tid === "number" &&
    (session_status === null ||
      (typeof session_status === "object" &&
        (session_status as Record<string, unknown>).type ===
          "session/status")) &&
    (session_status_ts === null || typeof session_status_ts === "number") &&
    (permission_mode === null || typeof permission_mode === "string") &&
    (turn_working_ts === null || typeof turn_working_ts === "number") &&
    [ask_user_question, permission_prompt].every(
      (prompt) =>
        prompt === null ||
        (typeof prompt === "object" &&
          typeof (prompt as Record<string, unknown>).tool_use_id === "string"),
    ) &&
    (agent_dialog === null ||
      (typeof agent_dialog === "object" &&
        typeof (agent_dialog as Record<string, unknown>).dialog_id ===
          "string")) &&
    (history_operations === null || isHistoryOperations(history_operations)) &&
    (mcp_status === null || isMcpStatusSnapshot(mcp_status)) &&
    isTaskStatusFile(status_file)
  );
}

export type HistoryReferences = {
  base?: TaskEventSeqEnvelope["base"];
  anchorBase?: TaskEventSeqEnvelope["anchor_base"];
  launcherBase?: TaskEventSeqEnvelope["launcher_base"];
  rowBase?: TaskEventSeqEnvelope["row_base"];
  ask?: TaskEventSeqEnvelope["ask"];
};

type ReferenceRule = "absent" | "nullable" | "non-null";

export function validateHistoryReferences(
  event: AgnosticEvent | "receipt" | undefined,
  seq: number | undefined,
  refs: HistoryReferences | undefined,
  frameType = typeof event === "string"
    ? event
    : (event?.type ?? "unconfirmedUserEvent"),
): void {
  if (refs?.ask !== undefined && seq === undefined)
    throw new Error(`Unexpected ask on ${frameType}`);
  const targets = historyReferenceTargets(event);
  for (const [field, value] of [
    ["base", refs?.base],
    ["anchor_base", refs?.anchorBase],
    ["launcher_base", refs?.launcherBase],
    ["row_base", refs?.rowBase],
  ] as const) {
    const target = targets[field];
    if (value === undefined && target?.optional) continue;
    const rule = target
      ? target.nullable
        ? "nullable"
        : "non-null"
      : "absent";
    validateReference(value, rule, seq, field, frameType, target?.allowSelf);
  }

  const ordinary = typeof event === "string" ? undefined : event;
  if (refs?.ask !== undefined) {
    const { ask } = refs;
    const valid =
      (Array.isArray(ask.questions) &&
        ask.answers === undefined &&
        ask.comment === undefined &&
        ((ordinary?.type === "item/started" &&
          ordinary.item_type !== "user_message" &&
          ordinary.input != null) ||
          (ordinary?.type === "item/completed" && ordinary.input != null))) ||
      (Array.isArray(ask.answers) &&
        ask.questions === undefined &&
        (ask.comment == null || typeof ask.comment === "string") &&
        ordinary?.type === "item/result" &&
        !ordinary.is_error);
    if (!valid) throw new Error(`Unexpected ask on ${frameType}`);
  }
  if (
    typeof event !== "string" &&
    event?.type === "item/started" &&
    event.item_type !== "user_message" &&
    typeof refs?.base === "number" &&
    refs.rowBase! > refs.base
  )
    throw new Error("Duplicate item base precedes its row_base");
}

function validateReference(
  value: number | null | undefined,
  rule: ReferenceRule,
  seq: number | undefined,
  field: string,
  frameType: string,
  allowSelf = false,
): void {
  if (rule === "absent") {
    if (value !== undefined)
      throw new Error(`Unexpected ${field} on ${frameType}`);
    return;
  }
  if (value === undefined)
    throw new Error(`Missing history ${field} on ${frameType}`);
  if (value === null) {
    if (rule === "non-null")
      throw new Error(`Null history ${field} on ${frameType}`);
    return;
  }
  if (
    !Number.isSafeInteger(value) ||
    value < 0 ||
    seq === undefined ||
    !Number.isSafeInteger(seq) ||
    (allowSelf ? value > seq : value >= seq)
  )
    throw new Error(`Invalid history base reference (${field})`);
}

function readBase(value: unknown, field: string): number | null | undefined {
  if (value === undefined || value === null || typeof value === "number")
    return value;
  throw new Error(`Invalid history base reference (${field})`);
}

interface FrameHandlers {
  onTaskMessage:
    | ((
        tid: number,
        event: AgnosticEvent,
        seq?: number,
        ts?: number,
        refs?: HistoryReferences,
        cursor?: number,
      ) => void)
    | null;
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
    | null;
  onControlMessage: ((msg: ControlMessage) => void) | null;

  reportClientError(message: string, detail?: unknown): void;
}

export class ServerFrameGate {
  private state: "awaiting" | "open" | "blocked" = "awaiting";

  constructor(
    private readonly onMismatch: (serverBuildId: string | null) => void,
    private readonly onOpen?: () => void,
  ) {}

  get isOpen() {
    return this.state === "open";
  }

  accept(raw: Record<string, unknown> | null): boolean {
    if (this.state !== "awaiting") return this.isOpen;
    if (
      raw?.type === "server_status" &&
      raw.protocol_fingerprint === PROTOCOL_FINGERPRINT
    ) {
      this.state = "open";
      this.onOpen?.();
      return true;
    }
    this.state = "blocked";
    this.onMismatch(
      raw?.type === "server_status" && typeof raw.build_id === "string"
        ? raw.build_id
        : null,
    );
    return false;
  }
}

function validateBrowserNonce(value: unknown): string | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== "string" || value.length === 0)
    throw new Error("Invalid browser_nonce");
  return value;
}

export function dispatchServerFrame(
  raw: Record<string, unknown>,
  handlers: FrameHandlers,
  gate?: ServerFrameGate,
) {
  const envelope = raw as Partial<TaskEventSeqEnvelope>;
  const userReceipt = raw as Partial<SequencedUserReceipt>;
  const seq = typeof envelope.seq === "number" ? envelope.seq : undefined;
  if (
    raw.ask !== undefined &&
    (raw.ask === null || typeof raw.ask !== "object")
  )
    throw new Error("Invalid history ask data");
  const refs: HistoryReferences | undefined =
    "base" in raw ||
    "anchor_base" in raw ||
    "launcher_base" in raw ||
    "row_base" in raw ||
    "ask" in raw
      ? {
          base: readBase(envelope.base, "base"),
          anchorBase: readBase(envelope.anchor_base, "anchor_base"),
          launcherBase: readBase(envelope.launcher_base, "launcher_base"),
          rowBase: readBase(raw.row_base, "row_base"),
          ask: raw.ask as AskData | undefined,
        }
      : undefined;
  const tid = envelope.tid;
  const taskEnvelope = raw.type === undefined && typeof tid === "number";
  const ordinary =
    taskEnvelope && !("unconfirmedUserEvent" in raw)
      ? envelope.event
      : undefined;
  const receipt = taskEnvelope && "unconfirmedUserEvent" in raw;
  const browserNonce = receipt
    ? validateBrowserNonce(userReceipt.browser_nonce)
    : undefined;
  if (
    ordinary?.type === "item/started" &&
    ordinary.item_type === "user_message"
  )
    validateBrowserNonce(ordinary.browser_nonce);
  const nativeUuid =
    typeof userReceipt.native_uuid === "string"
      ? userReceipt.native_uuid
      : undefined;
  validateHistoryReferences(
    receipt && (browserNonce || nativeUuid) ? "receipt" : ordinary,
    seq,
    refs,
    receipt
      ? "unconfirmed user event"
      : typeof raw.type === "string"
        ? raw.type
        : undefined,
  );
  const accept = (frame: Record<string, unknown> | null = raw) =>
    gate?.accept(frame) ?? true;
  if (raw.type === "tasks_list" || raw.type === "tasks_resume") {
    if (
      (raw.type === "tasks_list"
        ? typeof raw.complete !== "boolean"
        : !Array.isArray(raw.deleted) ||
          raw.deleted.some(
            (tid: unknown) =>
              typeof tid !== "number" || !Number.isSafeInteger(tid) || tid <= 0,
          ) ||
          typeof raw.draft_images_seq !== "number" ||
          !Number.isSafeInteger(raw.draft_images_seq) ||
          raw.draft_images_seq < 0) ||
      !Array.isArray(raw.tasks) ||
      (raw.history_tid !== undefined &&
        (typeof raw.history_tid !== "number" ||
          !Number.isSafeInteger(raw.history_tid) ||
          raw.history_tid <= 0 ||
          !raw.tasks.some(
            (row: unknown) =>
              typeof row === "object" &&
              row !== null &&
              "tid" in row &&
              row.tid === raw.history_tid,
          )))
    )
      throw new Error(
        raw.type === "tasks_list"
          ? "Invalid tasks list message"
          : "Invalid tasks resume message",
      );
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (raw.type === "history_operations") {
    if (typeof tid !== "number" || !isHistoryOperations(raw.history_operations))
      throw new Error("Invalid history operations message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (raw.type === "task_mcp_status") {
    if (typeof tid !== "number" || !isMcpStatusSnapshot(raw.snapshot))
      throw new Error("Invalid MCP status message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (raw.type === "task_status_file") {
    if (typeof tid !== "number" || !isTaskStatusFile(raw.status_file))
      throw new Error("Invalid task status file message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (raw.type === "task_state") {
    if (!isTaskStateMessage(raw)) throw new Error("Invalid task state message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (
    typeof raw.type === "string" &&
    Object.hasOwn(controlMessageTypes, raw.type)
  ) {
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (taskEnvelope) {
    if (receipt) {
      if (typeof userReceipt.seq !== "number") {
        if (!accept(null)) return;
        handlers.reportClientError(
          "Unconfirmed user event is missing its sequence",
          raw,
        );
        return;
      }
      if (!accept()) return;
      handlers.onUnconfirmedUserMessage?.(
        tid,
        userReceipt.unconfirmedUserEvent as AgnosticEvent,
        browserNonce,
        nativeUuid,
        userReceipt.agent_acked === true,
        userReceipt.seq,
        typeof userReceipt.correlation_id === "string"
          ? userReceipt.correlation_id
          : undefined,
        refs?.base,
      );
    } else if (ordinary) {
      const ts =
        typeof raw.ts === "number" && raw.ts !== 0 ? raw.ts : undefined;
      const cursor = raw.cursor;
      if (
        cursor !== undefined &&
        (ordinary.type !== "item/delta" ||
          seq === undefined ||
          typeof cursor !== "number" ||
          !Number.isSafeInteger(cursor) ||
          cursor < 0)
      )
        throw new Error("Invalid history cursor");
      if (accept())
        handlers.onTaskMessage?.(tid, ordinary, seq, ts, refs, cursor);
    } else {
      if (!accept(null)) return;
      handlers.reportClientError(
        `Invalid task envelope for task ${tid}: missing event payload`,
        raw,
      );
    }
  } else {
    if (!accept(null)) return;
    const kind = typeof raw.type === "string" ? raw.type : "unknown";
    handlers.reportClientError(`Unknown WebSocket message type: ${kind}`, raw);
  }
}
