import { historyReferenceTargets } from "./historyReferenceTargets";
import { PROTOCOL_FINGERPRINT } from "./generated/protocol";
import type { AgnosticEvent, ControlMessage } from "./protocol";

function isHistoryOperationsMessage(raw: Record<string, unknown>): boolean {
  if (
    typeof raw.tid !== "number" ||
    typeof raw.history_operations !== "object" ||
    raw.history_operations === null
  )
    return false;
  const operations = raw.history_operations as Record<string, unknown>;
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
      (mechanism !== "claude_command" && mechanism !== "codex_native") ||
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

export interface HistoryReferences {
  base?: number | null;
  anchorBase?: number | null;
  launcherBase?: number | null;
  mergeBase?: number | null;
}

type ReferenceRule = "absent" | "nullable" | "non-null";

export function validateHistoryReferences(
  event: AgnosticEvent | "receipt" | undefined,
  seq: number | undefined,
  refs: HistoryReferences | undefined,
  frameType = typeof event === "string"
    ? event
    : (event?.type ?? "unconfirmedUserEvent"),
): void {
  const targets = historyReferenceTargets(event, refs?.mergeBase !== undefined);
  for (const [field, value] of [
    ["base", refs?.base],
    ["anchor_base", refs?.anchorBase],
    ["launcher_base", refs?.launcherBase],
    ["merge_base", refs?.mergeBase],
  ] as const) {
    const target = targets[field];
    const rule = target
      ? target.nullable
        ? "nullable"
        : "non-null"
      : "absent";
    validateReference(value, rule, seq, field, frameType);
  }
}

function validateReference(
  value: number | null | undefined,
  rule: ReferenceRule,
  seq: number | undefined,
  field: string,
  frameType: string,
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
    value >= seq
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
      ) => void)
    | null;
  onHistoryBoundaryReplaced:
    | ((tid: number, event: AgnosticEvent, seq: number, ts?: number) => void)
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
  const seq = typeof raw.seq === "number" ? raw.seq : undefined;
  const refs: HistoryReferences | undefined =
    "base" in raw ||
    "anchor_base" in raw ||
    "launcher_base" in raw ||
    "merge_base" in raw
      ? {
          base: readBase(raw.base, "base"),
          anchorBase: readBase(raw.anchor_base, "anchor_base"),
          launcherBase: readBase(raw.launcher_base, "launcher_base"),
          mergeBase: readBase(raw.merge_base, "merge_base"),
        }
      : undefined;
  const tid = raw.tid;
  const taskEnvelope = raw.type === undefined && typeof tid === "number";
  const ordinary =
    taskEnvelope && !("unconfirmedUserEvent" in raw)
      ? (raw.event as AgnosticEvent | undefined)
      : undefined;
  const receipt = taskEnvelope && "unconfirmedUserEvent" in raw;
  const browserNonce = receipt
    ? validateBrowserNonce(raw.browser_nonce)
    : undefined;
  if (
    ordinary?.type === "item/started" &&
    ordinary.item_type === "user_message"
  )
    validateBrowserNonce(ordinary.browser_nonce);
  if (raw.type === "cydo/submission_duplicate")
    validateBrowserNonce(raw.browser_nonce);
  const nativeUuid =
    typeof raw.native_uuid === "string" ? raw.native_uuid : undefined;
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
  if (raw.type === "tasks_list") {
    if (typeof raw.complete !== "boolean" || !Array.isArray(raw.tasks))
      throw new Error("Invalid tasks list message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (raw.type === "task_history_boundary_replaced") {
    if (
      typeof raw.tid !== "number" ||
      typeof raw.seq !== "number" ||
      !raw.event
    )
      throw new Error("Invalid task replacement envelope");
    if (!accept()) return;
    handlers.onHistoryBoundaryReplaced?.(
      raw.tid,
      raw.event as AgnosticEvent,
      raw.seq,
      typeof raw.ts === "number" && raw.ts !== 0 ? raw.ts : undefined,
    );
  } else if (raw.type === "history_operations") {
    if (!isHistoryOperationsMessage(raw))
      throw new Error("Invalid history operations message");
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (
    raw.type === "task_created" ||
    raw.type === "task_updated" ||
    raw.type === "task_prompts" ||
    raw.type === "task_settings" ||
    raw.type === "task_write_result" ||
    raw.type === "task_reload" ||
    raw.type === "title_update" ||
    raw.type === "task_history_start" ||
    raw.type === "task_history_end" ||
    raw.type === "workspaces_list" ||
    raw.type === "task_types_list" ||
    raw.type === "project_task_types_list" ||
    raw.type === "agents_list" ||
    raw.type === "cydo/submission_duplicate" ||
    raw.type === "cydo/submission_rejected" ||
    raw.type === "error" ||
    raw.type === "undo_preview" ||
    raw.type === "undo_result" ||
    raw.type === "suggestions_update" ||
    raw.type === "ask_user_question" ||
    raw.type === "ask_user_draft_updated" ||
    raw.type === "permission_prompt" ||
    raw.type === "permission_draft_updated" ||
    raw.type === "permission_prompt_timeout_cancelled" ||
    raw.type === "draft_updated" ||
    raw.type === "draft_images_updated" ||
    raw.type === "server_status" ||
    raw.type === "task_deleted" ||
    raw.type === "notices_list" ||
    raw.type === "agent_usage" ||
    raw.type === "focus_hint" ||
    raw.type === "scan_status"
  ) {
    if (accept()) handlers.onControlMessage?.(raw as unknown as ControlMessage);
  } else if (taskEnvelope) {
    if (receipt) {
      if (typeof raw.seq !== "number") {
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
        raw.unconfirmedUserEvent as AgnosticEvent,
        browserNonce,
        nativeUuid,
        raw.agent_acked === true,
        raw.seq,
        typeof raw.correlation_id === "string" ? raw.correlation_id : undefined,
        refs?.base,
      );
    } else if (ordinary) {
      const ts =
        typeof raw.ts === "number" && raw.ts !== 0 ? raw.ts : undefined;
      if (accept()) handlers.onTaskMessage?.(tid, ordinary, seq, ts, refs);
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
