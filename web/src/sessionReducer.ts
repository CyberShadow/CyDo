import type { StopHookSummary } from "./protocol";
// Pure task state reducers — no React dependency.
//
// Mutate only values owned by the current write batch, acquiring the parent
// before replacing a child. Acquire ownership at the point of writing.

import { mintMessageId } from "./messageId";
import {
  validateHistoryReferences,
  type HistoryReferences,
} from "./frameDispatch";
import type {
  AssistantContentBlock,
  TaskState as SessionState,
  DisplayMessage,
  NativeTaskRun,
  ToolResultContent,
  FileEdit,
  FileChangePayload,
  FileEditOp,
  FileEditSource,
  FileEditStatus,
  Block,
  ItemEnrichment,
} from "./types";
import type { HistoryBoundary } from "./types";
import {
  matchesHistoryContextTarget,
  isHistoryItemTarget,
  isRootSubmissionClaim,
  isUserEcho,
  matchesHistoryConsumption,
  sameHistoryRun,
  sameUserScope,
  type HistoryUserIdentity,
} from "./historyReferenceTargets";
import { itemBlockKey } from "./types";
import { WriteBatch } from "./writeBatch";
import { toolIs } from "./toolIdentity";
import { isAskBlock } from "./askUserQuestion";
import { normalizeFilePath } from "./lib/localFileLinks";
import type {
  AgnosticEvent,
  AgentContextEvent,
  ResultMessage,
  SystemInitMessage,
  SystemMetadataMessage,
  SystemStatusMessage,
  SystemCompactBoundaryMessage,
  SystemTaskStartedMessage,
  TaskUpdatedEvent,
  SystemTaskNotificationMessage,
  SummaryMessage,
  RateLimitEventMessage,
  ItemStartedEvent,
  ItemDeltaEvent,
  ItemAbandonedEvent,
  ItemCompletedEvent,
  ItemResultEvent,
  ItemDeniedEvent,
  ItemPermissionEvent,
  TurnStopEvent,
  TurnDeltaEvent,
  UserMessageConsumedEvent,
  StderrMessage,
  CydoItemEnrichedEvent,
} from "./protocol";
import {
  fileEditPayloadFromNormalizedChange,
  getApplyPatchFileChanges,
  getBashEditDiff,
  getBashEditDiffFileChanges,
  parseCodexFileChanges,
  toFileEditOperation,
} from "./lib/fileChanges";

function getExtras(msg: {
  extras?: Record<string, unknown>;
}): Record<string, unknown> | undefined {
  const extras = msg.extras;
  if (
    extras &&
    typeof extras === "object" &&
    !Array.isArray(extras) &&
    Object.keys(extras).length > 0
  ) {
    return extras;
  }
  return undefined;
}

function mergeExtras(
  earlier: Record<string, unknown> | undefined,
  later: Record<string, unknown> | undefined,
): Record<string, unknown> | undefined {
  return earlier && later ? { ...earlier, ...later } : (later ?? earlier);
}

function contentExtras(content: unknown): Record<string, unknown> | undefined {
  if (!Array.isArray(content)) return undefined;
  let extras: Record<string, unknown> | undefined;
  for (const block of content as unknown[]) {
    if (typeof block === "object" && block !== null && "extras" in block)
      extras = mergeExtras(
        extras,
        getExtras(block as import("./protocol").ContentBlock),
      );
  }
  return extras;
}

/** Append `event` to `msg.rawSource` and accumulate its seq into `msg.seq`.
 *  Mutates `msg` in place — callers must already own the message. */
function appendRawSource(
  b: WriteBatch,
  msg: DisplayMessage,
  event: unknown,
  seq?: number,
): void {
  const prevRaw = msg.rawSource;
  if (Array.isArray(prevRaw)) {
    const raw = b.array(prevRaw);
    msg.rawSource = raw;
    raw.push(event);
  } else {
    msg.rawSource = prevRaw ? b.adopt([prevRaw, event]) : event;
  }

  if (seq != null) {
    const prevSeq = msg.seq;
    if (Array.isArray(prevSeq)) {
      msg.seq = b.array(prevSeq);
      msg.seq.push(seq);
    } else {
      msg.seq = prevSeq != null ? b.adopt([prevSeq, seq]) : seq;
    }
  }
}

interface BuildEditsParams {
  toolUseId: string;
  messageId: string;
  status: FileEditStatus;
  source: FileEditSource;
  turnId?: string;
}

function buildFileEdit(
  params: BuildEditsParams,
  path: string,
  op: FileEditOp,
  payload: FileChangePayload,
  changeIndex: number,
): FileEdit {
  return {
    toolUseId: params.toolUseId,
    messageId: params.messageId,
    filePath: path,
    type: op === "update" || op === "edit" ? "edit" : "write",
    op,
    status: params.status,
    payload,
    source: params.source,
    changeIndex,
    turnId: params.turnId,
  };
}

function buildEditsFromApplyPatchInput(
  input: Record<string, unknown>,
  toolUseId: string,
  messageId: string,
  status: FileEditStatus,
): FileEdit[] {
  const changes = getApplyPatchFileChanges(input);
  const edits: FileEdit[] = [];
  for (let i = 0; i < changes.length; i++) {
    const change = changes[i]!;
    const path = change.path;
    if (!path) continue;
    const op = toFileEditOperation(change.op) ?? "update";
    edits.push(
      buildFileEdit(
        {
          toolUseId,
          messageId,
          status,
          source: "codex-apply_patch-history",
        },
        path,
        op,
        fileEditPayloadFromNormalizedChange(change),
        i,
      ),
    );
  }
  return edits;
}

function buildEditsFromCodexFileChangeEvent(
  rawEvent: unknown,
  toolUseId: string,
  messageId: string,
  status: FileEditStatus,
): FileEdit[] {
  const parsedRaw =
    typeof rawEvent === "string" ? tryParseJson(rawEvent) : rawEvent;
  if (!parsedRaw || typeof parsedRaw !== "object" || Array.isArray(parsedRaw))
    return [];
  const raw = parsedRaw as Record<string, unknown>;
  const params =
    raw.params && typeof raw.params === "object" && !Array.isArray(raw.params)
      ? (raw.params as Record<string, unknown>)
      : null;
  const item =
    params?.item &&
    typeof params.item === "object" &&
    !Array.isArray(params.item)
      ? (params.item as Record<string, unknown>)
      : null;
  const turnId = typeof params?.turnId === "string" ? params.turnId : undefined;
  if (!item || !Array.isArray(item.changes)) return [];

  const { changes } = parseCodexFileChanges({ changes: item.changes });
  const edits: FileEdit[] = [];
  for (let i = 0; i < changes.length; i++) {
    const change = changes[i]!;
    const path = change.path;
    if (!path) continue;
    const op = toFileEditOperation(change.op) ?? "update";
    edits.push(
      buildFileEdit(
        {
          toolUseId,
          messageId,
          status,
          source: "codex-fileChange",
          turnId,
        },
        path,
        op,
        fileEditPayloadFromNormalizedChange(change),
        i,
      ),
    );
  }
  return edits;
}

// ---------------------------------------------------------------------------
// Individual reducers
// ---------------------------------------------------------------------------

function reduceParseError(
  b: WriteBatch,
  s: SessionState,
  label: string,
  detail: string,
  rawSource: unknown,
  dumpSource: boolean = true,
  seq?: number,
): SessionState {
  const t = b.object(s);
  const id = mintMessageId(t, "parse-error", seq);
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "system" as const,
      subtype: "parse_error" as const,
      content: [
        {
          type: "text" as const,
          text: dumpSource
            ? `${label}: ${detail}\n${JSON.stringify(rawSource, null, 2)}`
            : `${label}: ${detail}`,
        },
      ],
      rawSource,
      seq,
    }),
  );
  return t;
}

function reduceSessionInitBootstrap(
  b: WriteBatch,
  s: SessionState,
  msg: SystemInitMessage,
): SessionState {
  const t = b.object(s);
  // Preserve the configured agent key separately from the runtime driver so
  // pre-task_updated blocks still get the correct driver identity.
  t.driver = msg.agent ?? t.driver;
  t.agentName = msg.agent_name ?? t.agentName;
  t.model = msg.model;
  t.sessionInfo = b.adopt({
    version: msg.agent_version,
    sessionId: msg.session_id,
    cwd: msg.cwd,
    tools: msg.tools,
    permission_mode: msg.permission_mode,
    mcp_servers: msg.mcp_servers,
    agents: msg.agents,
    api_key_source: msg.api_key_source,
    skills: msg.skills,
    plugins: msg.plugins,
    fast_mode_state: msg.fast_mode_state,
    agent: msg.agent,
    agent_name: msg.agent_name,
  });
  t.livePermissionMode = undefined;
  t.sessionStatus = null;
  t.compactOutputChars = null;
  t.turnWorking = false;
  return t;
}

function reduceSessionMetadata(
  b: WriteBatch,
  s: SessionState,
  msg: SystemMetadataMessage,
  seq?: number,
): SessionState {
  const t = b.object(s);
  const metadataMsg = b.adopt<DisplayMessage>({
    id: mintMessageId(t, "metadata", seq),
    type: "system" as const,
    subtype: "metadata" as const,
    content: [],
    rawSource: msg,
    seq,
  });
  t.model = msg.model;
  t.messages = b.array(t.messages);
  t.messages.push(metadataMsg);
  return t;
}

function reduceSystemInit(
  b: WriteBatch,
  s: SessionState,
  msg: SystemInitMessage,
  seq?: number,
): SessionState {
  const t = reduceSessionInitBootstrap(b, s, msg);
  const initMsg = b.adopt<DisplayMessage>({
    id: mintMessageId(t, "init", seq),
    type: "system" as const,
    subtype: "init" as const,
    content: [],
    rawSource: msg,
    seq,
  });
  t.messages = b.array(t.messages);
  t.messages.push(initMsg);
  return t;
}

function reduceSystemStatus(
  b: WriteBatch,
  s: SessionState,
  msg: SystemStatusMessage,
  seq?: number,
): SessionState {
  void seq;
  const status =
    typeof msg.status === "string" && msg.status.trim().length > 0
      ? msg.status
      : null;
  const compactOutputChars = status ? (msg.compact_output_chars ?? null) : null;
  const permission = msg.permission_mode || s.livePermissionMode;
  if (
    s.sessionStatus === status &&
    s.compactOutputChars === compactOutputChars &&
    s.livePermissionMode === permission
  )
    return s;
  const t = b.object(s);
  t.sessionStatus = status;
  t.compactOutputChars = compactOutputChars;
  t.livePermissionMode = permission;
  return t;
}

function reduceStopHookSummary(
  b: WriteBatch,
  s: SessionState,
  msg: StopHookSummary,
  seq?: number,
): SessionState {
  const parts: string[] = [];
  for (const hook of msg.hookInfos) {
    parts.push(
      typeof hook === "string"
        ? "undefined (undefinedms)"
        : `${hook.command} (${hook.durationMs}ms)`,
    );
  }
  const summary = parts.join(", ");
  const prefix = msg.preventedContinuation
    ? "Stop hook prevented continuation"
    : `Stop hook${Number(msg.hookCount) > 1 ? "s" : ""}`;
  const text = `${prefix}: ${summary}`;

  const t = b.object(s);
  const id = mintMessageId(t, "stop-hook", seq);
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "system" as const,
      subtype: "stop_hook_summary" as const,
      content: [{ type: "text" as const, text }],
      rawSource: msg,
      seq,
    }),
  );
  return t;
}

function reduceCompactBoundary(
  b: WriteBatch,
  s: SessionState,
  msg: SystemCompactBoundaryMessage,
  seq?: number,
): SessionState {
  const t = b.object(s);
  const id = mintMessageId(t, "compact", seq);
  const cm = msg.compact_metadata;
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "compact_boundary" as const,
      nativeId: msg.uuid,
      originSeq: seq,
      content: [],
      compactMetadata: cm
        ? { trigger: cm.trigger, preTokens: cm.pre_tokens }
        : undefined,
      rawSource: msg,
      seq,
    }),
  );
  return t;
}

// History targets

function applyOutlinePrefixUserOrigin(
  b: WriteBatch,
  s: SessionState,
  origin: number,
  nativeOrigin: string,
  steering = false,
): SessionState {
  const index = s.outlinePrefix.findIndex(
    (entry) => entry.kind === "user" && entry.origin === origin,
  );
  if (index === -1) return s;
  const entry = s.outlinePrefix[index]!;
  const prefix = b.array(s.outlinePrefix);
  prefix[index] = {
    ...entry,
    native_origin: nativeOrigin,
    steering: entry.steering || steering,
  };
  const next = b.object(s);
  next.outlinePrefix = prefix;
  return next;
}

function dropOutlinePrefix(
  b: WriteBatch,
  s: SessionState,
  field: "origin" | "row",
  base: number,
  user = false,
): SessionState {
  if (
    !s.outlinePrefix.some(
      (entry) => entry[field] === base && (!user || entry.kind === "user"),
    )
  )
    return s;
  const t = b.object(s);
  t.outlinePrefix = s.outlinePrefix.filter(
    (entry) => entry[field] !== base || (user && entry.kind !== "user"),
  );
  return t;
}

export function classifyBase(
  s: SessionState,
  base: number | null,
): "none" | "outside" | "inside" {
  if (base === null) return "none";
  return base < s.historyWindowStart ? "outside" : "inside";
}

function assertOrigin(
  actual: number | undefined,
  base: number | null,
  target: string,
): void {
  if (actual !== base)
    throw new Error(
      `History base ${base} does not match ${target} origin ${actual}`,
    );
}

type RunEvent = SystemTaskNotificationMessage | TaskUpdatedEvent;
type LauncherTarget = {
  key: string;
  block: Block;
  task: NativeTaskRun;
  current: boolean;
};
type RunTarget = { launcher: LauncherTarget } | { standalone: number };

function findStandaloneTask(
  s: SessionState,
  event: RunEvent,
  base?: number,
): number {
  return s.messages.findIndex((message) => {
    if (
      message.taskState === undefined ||
      (base !== undefined && message.originSeq !== base)
    )
      return false;
    const start = message.taskLifecycle;
    return (
      start?.type === "task/started" &&
      sameHistoryRun(start.task_id, start.run_id, event)
    );
  });
}

function resolveStandaloneTask(
  s: SessionState,
  event: RunEvent,
  base: number | null,
  index = findStandaloneTask(s, event),
): number | undefined {
  if (classifyBase(s, base) !== "inside") return undefined;
  if (index < 0)
    throw new Error(`Missing standalone start for run ${event.task_id}`);
  assertOrigin(
    s.messages[index]!.originSeq,
    base,
    `standalone start for run ${event.task_id}`,
  );
  return index;
}

function findLauncherRun(
  s: SessionState,
  event: RunEvent,
  base?: number,
): LauncherTarget | undefined {
  for (const [key, block] of s.blocks) {
    const task = block.nativeTask;
    if (
      block.type === "tool_use" &&
      (base === undefined || block.originSeq === base) &&
      task !== undefined &&
      sameHistoryRun(task.taskId, task.runId, event)
    )
      return { key, block, task, current: true };
  }
  return undefined;
}

function findPriorLauncherRun(
  s: SessionState,
  event: RunEvent,
  base: number,
): LauncherTarget | undefined {
  for (const [key, block] of s.blocks) {
    if (
      block.originSeq === base &&
      block.nativeTask &&
      block.priorNativeTasks?.some((task) =>
        sameHistoryRun(task.taskId, task.runId, event),
      )
    )
      return { key, block, task: block.nativeTask, current: false };
  }
  return undefined;
}

function resolveLauncherRun(
  s: SessionState,
  event: RunEvent,
  base: number | null,
  launcher = findLauncherRun(s, event),
): LauncherTarget | undefined {
  if (classifyBase(s, base) !== "inside") return undefined;
  launcher ??= findPriorLauncherRun(s, event, base!);
  if (!launcher) throw new Error(`Missing launcher for run ${event.task_id}`);
  assertOrigin(
    launcher.block.originSeq,
    base,
    `launcher for run ${event.task_id}`,
  );
  return launcher;
}

function resolveRunOwner(
  s: SessionState,
  event: TaskUpdatedEvent,
  base: number | null,
): RunTarget | undefined {
  if (base === null || classifyBase(s, base) === "outside") return undefined;
  const launcher =
    findLauncherRun(s, event, base) ?? findPriorLauncherRun(s, event, base);
  return launcher
    ? { launcher }
    : {
        standalone: resolveStandaloneTask(
          s,
          event,
          base,
          findStandaloneTask(s, event, base),
        )!,
      };
}

function resolveItemBase(
  s: SessionState,
  itemId: string,
  base: number | null,
  kind: "item" | "tool" = "item",
): { blockKey: string; block: Block } | undefined {
  switch (classifyBase(s, base)) {
    case "outside":
    case "none":
      return undefined;
    case "inside": {
      const blockKey = s.itemIdMap.get(itemId);
      const block = blockKey === undefined ? undefined : s.blocks.get(blockKey);
      if (
        blockKey === undefined ||
        !block ||
        !isHistoryItemTarget(block.type, kind === "tool" ? "tool" : "block")
      )
        throw new Error(`Missing item ${itemId} for history base ${base}`);
      assertOrigin(block.originSeq, base, `item ${itemId}`);
      return { blockKey, block };
    }
  }
}

function contextTargetIndex(
  s: SessionState,
  owner: AgentContextEvent["owner"],
  base: number | null,
): number {
  const target = `context target ${owner.kind}:${owner.id}`;
  if (classifyBase(s, base) === "outside") return -1;
  if (owner.kind === "tool") {
    const item = resolveItemBase(s, owner.id, base, "tool")!;
    const index = findBlockMessageIndex(s.messages, item.blockKey);
    if (index >= 0) return index;
  } else {
    for (let i = s.messages.length - 1; i >= 0; i--) {
      const message = s.messages[i]!;
      if (matchesHistoryContextTarget(message, owner.id, base)) return i;
    }
  }
  throw new Error(`Missing ${target}`);
}

export function historyUserIdentity(row: DisplayMessage): HistoryUserIdentity {
  return {
    uuid: row.uuid,
    nonce: row.nonce,
    expectedNative: row.expectedNativeUuid,
    nativeSubmission: row.nativeSubmissionUuid,
    correlation: row.correlationId,
    parent: row.parentToolUseId ?? undefined,
    sidechain: row.isSidechain,
    pending: row.pending,
    provisional: row.isProvisional,
  };
}

function indexUserRows(
  messages: readonly DisplayMessage[],
): Map<number, number> {
  const origins = new Map<number, number>();
  messages.forEach((row, index) => {
    if (row.type === "user" && row.storedUser && row.originSeq !== undefined)
      origins.set(row.originSeq, index);
  });
  return origins;
}

export function resolveUserRow(
  s: SessionState,
  base: number | null,
  check: (row: DisplayMessage) => boolean,
  target: string,
  origins?: ReadonlyMap<number, number>,
): { index: number; row: DisplayMessage } | undefined {
  if (classifyBase(s, base) !== "inside") return undefined;
  const index = origins
    ? (origins.get(base!) ?? -1)
    : s.messages.findIndex(
        (row) =>
          row.type === "user" &&
          row.storedUser &&
          row.originSeq === base &&
          check(row),
      );
  const row = s.messages[index];
  assertOrigin(
    row && (!origins || check(row)) ? row.originSeq : undefined,
    base,
    target,
  );
  return { index, row: row! };
}

type TaskLifecycleEvent =
  | SystemTaskStartedMessage
  | SystemTaskNotificationMessage
  | TaskUpdatedEvent;

function isTerminalNotification(event: TaskLifecycleEvent): boolean {
  return event.type === "task/notification" && event.status !== "running";
}

function canApplyTaskChange(
  current: { status: string; terminalNotified?: true },
  event: TaskLifecycleEvent,
  status?: string,
): boolean {
  return (
    !current.terminalNotified &&
    (isTerminalNotification(event) ||
      current.status === "running" ||
      status === undefined ||
      current.status === status)
  );
}

function withNativeTaskState(
  b: WriteBatch,
  s: SessionState,
  { key, block, task, current }: LauncherTarget,
  event: TaskLifecycleEvent,
  change: Partial<NativeTaskRun>,
  seq?: number,
): SessionState {
  const t = b.object(s);
  if (current && canApplyTaskChange(task, event, change.status)) {
    t.blocks = b.map(t.blocks);
    const updated = b.object(block);
    const { foreground, ...details } = change;
    updated.nativeTask = {
      ...task,
      ...details,
      ...(isTerminalNotification(event) && { terminalNotified: true }),
      foreground:
        (task.status === "running" ? foreground : undefined) ?? task.foreground,
    };
    t.blocks.set(key, updated);
  }
  appendItemRawSource(b, t, key, event, seq);
  return t;
}

function reduceTaskLifecycle(
  b: WriteBatch,
  s: SessionState,
  msg: SystemTaskStartedMessage | SystemTaskNotificationMessage,
  seq: number | undefined,
  refs: HistoryReferences,
): SessionState {
  const base = refs.base as number | null;
  let standalone: number | undefined;
  if (msg.type === "task/started") {
    const classification = classifyBase(s, base);
    if (classification === "outside") return s;
    if (classification === "inside") {
      const { blockKey: key, block } = resolveItemBase(
        s,
        msg.tool_use_id!,
        base,
        "tool",
      )!;
      const t = b.object(s);
      if (
        block.nativeTask &&
        (sameHistoryRun(block.nativeTask.taskId, block.nativeTask.runId, msg) ||
          block.priorNativeTasks?.some((run) =>
            sameHistoryRun(run.taskId, run.runId, msg),
          ))
      ) {
        appendItemRawSource(b, t, key, msg, seq);
        return t;
      }
      t.blocks = b.map(t.blocks);
      const updated = b.object(block);
      if (block.nativeTask) {
        const { taskId, runId } = block.nativeTask;
        updated.priorNativeTasks = [
          ...(block.priorNativeTasks ?? []),
          { taskId, runId },
        ];
      }
      updated.nativeTask = {
        taskId: msg.task_id,
        runId: msg.run_id,
        status: "running",
        foreground: !msg.is_backgrounded,
      };
      t.blocks.set(key, updated);
      appendItemRawSource(b, t, key, msg, seq);
      return t;
    }
  } else {
    standalone = resolveStandaloneTask(s, msg, base);
    const launcher = refs.launcherBase as number | null;
    if (classifyBase(s, launcher) === "outside") return s;
    const target = resolveLauncherRun(s, msg, launcher);
    if (target)
      return withNativeTaskState(
        b,
        s,
        target,
        msg,
        {
          status: msg.status,
          summary: msg.summary,
        },
        seq,
      );
  }

  const standaloneState =
    standalone === undefined ? undefined : s.messages[standalone]!.taskState;
  if (
    standaloneState &&
    msg.type === "task/notification" &&
    !canApplyTaskChange(standaloneState, msg, msg.status)
  )
    return updateStandaloneTask(b, s, standalone!, msg, undefined, seq);

  const t = b.object(s);
  const id = mintMessageId(t, "task", seq);
  let text: string;
  if (msg.type === "task/started") {
    const desc = msg.description || msg.task_id;
    const typeLabel = msg.task_type ? ` [${msg.task_type}]` : "";
    text = `Task started: ${desc}${typeLabel}`;
  } else {
    text = `Task ${msg.status}: ${msg.summary || msg.task_id}`;
  }
  t.messages = b.array(t.messages);
  if (msg.type === "task/notification" && standaloneState) {
    const started = b.object(t.messages[standalone!]!);
    t.messages[standalone!] = started;
    started.taskState = {
      ...standaloneState,
      status: msg.status,
      ...(isTerminalNotification(msg) && { terminalNotified: true }),
    };
  }
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "system" as const,
      subtype: "task_lifecycle" as const,
      extraFields: getExtras(msg),
      content: [{ type: "text" as const, text }],
      rawSource: msg,
      seq,
      taskLifecycle: msg,
      ...(msg.type === "task/started" && {
        originSeq: seq,
        taskState: { status: "running" },
      }),
    }),
  );
  return t;
}

function reduceTaskUpdated(
  b: WriteBatch,
  s: SessionState,
  msg: TaskUpdatedEvent,
  base: number | null,
  seq?: number,
): SessionState {
  const target = resolveRunOwner(s, msg, base);
  if (!target) return s;
  const change = {
    ...(msg.status !== undefined && { status: msg.status }),
    ...(msg.error !== undefined && { error: msg.error }),
  };
  if ("launcher" in target)
    return withNativeTaskState(
      b,
      s,
      target.launcher,
      msg,
      {
        ...change,
        ...(msg.is_backgrounded && { foreground: false }),
      },
      seq,
    );
  if (
    msg.status === undefined &&
    msg.error === undefined &&
    !getExtras(msg) &&
    !s.messages[target.standalone]?.taskState?.terminalNotified
  )
    return s;
  return updateStandaloneTask(b, s, target.standalone, msg, change, seq);
}

function updateStandaloneTask(
  b: WriteBatch,
  s: SessionState,
  index: number,
  event: TaskLifecycleEvent,
  change: { status?: string; error?: string } | undefined,
  seq?: number,
): SessionState {
  const t = b.object(s);
  t.messages = b.array(t.messages);
  const updated = b.object(t.messages[index]!);
  t.messages[index] = updated;
  if (
    updated.taskState &&
    change &&
    canApplyTaskChange(updated.taskState, event, change.status)
  ) {
    updated.taskState = { ...updated.taskState, ...change };
  }
  if (event.type === "task/updated")
    updated.extraFields = mergeExtras(updated.extraFields, getExtras(event));
  appendRawSource(b, updated, event, seq);
  return t;
}

function reduceSummary(
  b: WriteBatch,
  s: SessionState,
  msg: SummaryMessage,
  seq?: number,
): SessionState {
  const t = b.object(s);
  const id = mintMessageId(t, "summary", seq);
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "summary" as const,
      content: [{ type: "text" as const, text: msg.summary || "" }],
      rawSource: msg,
      seq,
    }),
  );
  return t;
}

export function reduceRateLimit(
  s: SessionState,
  msg: RateLimitEventMessage,
  seq?: number,
): SessionState {
  const id = mintMessageId(s, "ratelimit", seq);
  return {
    ...s,
    messages: [
      ...s.messages,
      {
        id,
        type: "rate_limit" as const,
        content: [],
        rateLimitInfo: msg.rate_limit_info,
        rawSource: msg,
        seq,
      },
    ],
  };
}

/** Lightweight file-edit tracker: records only metadata (toolUseId, messageId,
 *  filePath, type).  Actual file content is resolved on-demand by
 *  resolveEditContent() in FileViewer, avoiding string ops and memory
 *  overhead when the viewer is never opened. */
function appendTrackedEdits(
  b: WriteBatch,
  state: SessionState,
  edits: FileEdit[],
): SessionState {
  if (edits.length === 0) return state;
  const t = b.object(state);
  t.trackedFiles = b.map(t.trackedFiles);
  for (const edit of edits) {
    const path = normalizeFilePath(edit.filePath, t.sessionInfo?.cwd);
    const tracked = b.adopt({ ...edit, filePath: path });
    const paths = t.trackedEditPathsByToolUseId.get(edit.toolUseId);
    if (!paths?.has(path)) {
      t.trackedEditPathsByToolUseId = b.map(t.trackedEditPathsByToolUseId);
      const updated = paths ? b.map(paths) : b.adopt(new Map<string, true>());
      t.trackedEditPathsByToolUseId.set(edit.toolUseId, updated);
      updated.set(path, true);
    }
    const existing = t.trackedFiles.get(path);
    if (existing) {
      const file = b.object(existing);
      t.trackedFiles.set(path, file);
      file.edits = b.array(file.edits);
      file.edits.push(tracked);
    } else {
      t.trackedFiles.set(path, b.adopt({ path, edits: b.adopt([tracked]) }));
    }
  }
  return t;
}

function updateEditStatusByToolUseId(
  b: WriteBatch,
  state: SessionState,
  toolUseId: string,
  status: FileEditStatus,
): SessionState {
  const paths = state.trackedEditPathsByToolUseId.get(toolUseId);
  if (!paths) return state;
  let t = state;
  for (const path of paths.keys()) {
    const file = state.trackedFiles.get(path)!;
    let found = false;
    for (let i = 0; i < file.edits.length; i++) {
      const edit = file.edits[i]!;
      if (edit.toolUseId !== toolUseId) continue;
      found = true;
      if (edit.status === status) continue;
      t = b.object(t);
      t.trackedFiles = b.map(t.trackedFiles);
      const updated = b.object(t.trackedFiles.get(path)!);
      t.trackedFiles.set(path, updated);
      updated.edits = b.array(updated.edits);
      const ownedEdit = b.object(edit);
      updated.edits[i] = ownedEdit;
      ownedEdit.status = status;
    }
    if (!found) throw new Error(`No tracked edit for ${toolUseId} at ${path}`);
  }
  return t;
}

function cancelPendingFileEdits(
  b: WriteBatch,
  state: SessionState,
): SessionState {
  let t = state;
  for (const [path, file] of state.trackedFiles) {
    for (let i = 0; i < file.edits.length; i++) {
      const edit = file.edits[i]!;
      if (edit.status !== "pending") continue;
      t = b.object(t);
      t.trackedFiles = b.map(t.trackedFiles);
      const updated = b.object(t.trackedFiles.get(path)!);
      t.trackedFiles.set(path, updated);
      updated.edits = b.array(updated.edits);
      const ownedEdit = b.object(edit);
      updated.edits[i] = ownedEdit;
      ownedEdit.status = "cancelled";
    }
  }
  return t;
}

function trackResultFileEdits(
  b: WriteBatch,
  state: SessionState,
  toolResults: Array<{
    tool_use_id: string;
    content: ToolResultContent;
    is_error?: boolean;
  }>,
): SessionState {
  for (const block of toolResults) {
    if (block.is_error) continue;

    const blockKey =
      state.itemIdMap.get(block.tool_use_id) ?? block.tool_use_id;
    const toolBlock = state.blocks.get(blockKey);
    if (!toolBlock || toolBlock.type !== "tool_use") continue;

    const toolName = toolBlock.name;
    if (
      !toolName ||
      (!toolIs(
        toolName,
        toolBlock.driver,
        toolBlock.toolServer,
        "claude/Edit",
      ) &&
        !toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "claude/Write",
        ) &&
        !toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "codex/apply_patch",
        ) &&
        !toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "claude/Bash",
        ) &&
        !toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "agy/write_file",
        ) &&
        !toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "agy/edit_file",
        ))
    )
      continue;

    // Find the message containing this block for messageId (used for scroll-to)
    let messageId = "";
    for (let i = state.messages.length - 1; i >= 0; i--) {
      const m = state.messages[i]!;
      if (m.blockIds?.includes(blockKey)) {
        messageId = m.id;
        break;
      }
    }

    const input = (toolBlock.input ?? {}) as Record<string, unknown>;

    if (
      toolIs(toolName, toolBlock.driver, toolBlock.toolServer, "claude/Bash")
    ) {
      if (!toolBlock.result) continue;
      const toolResult = toolBlock.result.toolResult;
      const bashEditDiff = getBashEditDiff(toolResult);
      if (!bashEditDiff) continue;
      if (bashEditDiff.skipped) continue;
      if (state.trackedEditPathsByToolUseId.has(block.tool_use_id)) continue;
      const edits = getBashEditDiffFileChanges(bashEditDiff).map(
        (change, changeIndex) =>
          buildFileEdit(
            {
              toolUseId: block.tool_use_id,
              messageId,
              status: "applied",
              source: "claude-bashEditDiff",
            },
            change.path!,
            toFileEditOperation(change.op)!,
            { mode: "hunks", hunks: change.patchHunks! },
            changeIndex,
          ),
      );
      state = appendTrackedEdits(b, state, edits);
      continue;
    }

    if (
      toolIs(
        toolName,
        toolBlock.driver,
        toolBlock.toolServer,
        "codex/apply_patch",
      )
    ) {
      if (state.trackedEditPathsByToolUseId.has(block.tool_use_id)) continue;
      const edits = buildEditsFromApplyPatchInput(
        input,
        block.tool_use_id,
        messageId,
        "applied",
      );
      state = appendTrackedEdits(b, state, edits);
      continue;
    }

    const isAgyWrite = toolIs(
      toolName,
      toolBlock.driver,
      toolBlock.toolServer,
      "agy/write_file",
    );
    const isAgyEdit = toolIs(
      toolName,
      toolBlock.driver,
      toolBlock.toolServer,
      "agy/edit_file",
    );
    if (isAgyWrite || isAgyEdit) {
      if (typeof input.Path !== "string" || !input.Path) continue;
      const cwd = state.sessionInfo?.cwd;
      const filePath = normalizeFilePath(input.Path, cwd);
      const diff = Array.isArray(block.content)
        ? block.content.find(
            (entry) =>
              entry.type === "diff" &&
              typeof entry.path === "string" &&
              normalizeFilePath(entry.path, cwd) === filePath,
          )
        : undefined;
      state = appendTrackedEdits(b, state, [
        {
          toolUseId: block.tool_use_id,
          messageId,
          filePath,
          type: isAgyEdit ? "edit" : "write",
          op: isAgyEdit ? "edit" : "write",
          status: "applied",
          source: "agy-tool",
          payload:
            typeof diff?.newText === "string" &&
            (diff.oldText == null || typeof diff.oldText === "string")
              ? {
                  mode: "file_diff",
                  before: diff.oldText ?? "",
                  after: diff.newText,
                }
              : { mode: "none" },
        },
      ]);
      continue;
    }

    const filePath =
      typeof input.file_path === "string" ? input.file_path : null;
    if (!filePath) continue;

    state = appendTrackedEdits(b, state, [
      {
        toolUseId: block.tool_use_id,
        messageId,
        filePath,
        type: toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "claude/Edit",
        )
          ? "edit"
          : "write",
        op: toolIs(
          toolName,
          toolBlock.driver,
          toolBlock.toolServer,
          "claude/Edit",
        )
          ? "edit"
          : "write",
        status: "applied",
        source: "claude-tool",
        payload:
          toolIs(
            toolName,
            toolBlock.driver,
            toolBlock.toolServer,
            "claude/Write",
          ) && typeof input.content === "string"
            ? { mode: "full_content", content: input.content }
            : { mode: "none" },
      },
    ]);
  }
  return state;
}

function reduceResultMessage(
  b: WriteBatch,
  s: SessionState,
  msg: ResultMessage,
  rowBase: number | null,
  seq?: number,
): SessionState {
  // A result closes the root turn. Nested rows stay open until their
  // producer sends the matching scoped stop.
  const t = b.object(s);
  t.messages = b.array(t.messages);
  const messages = t.messages;

  const i = resolveStreamingRow(t, rowBase);
  if (i >= 0) {
    const updated = b.object(messages[i]!);
    updated.streaming = false;
    messages[i] = updated;

    // Closing the row finalizes item content. A tool settles only with its item/result.
    let blocksChanged = false;
    for (const itemId of updated.blockIds ?? []) {
      const block = t.blocks.get(itemId);
      if (block && !block.completed) {
        if (!blocksChanged) {
          t.blocks = b.map(t.blocks);
          blocksChanged = true;
        }
        const complete = b.object(block);
        t.blocks.set(itemId, complete);
        complete.completed = true;
      }
    }
    t.streamingMessageCount--;
  }

  const id = mintMessageId(t, "result", seq);
  const resultExtraFields = getExtras(msg);
  t.sessionStatus = null;
  t.compactOutputChars = null;
  t.turnWorking = false;
  t.totalCost = msg.total_cost_usd ?? t.totalCost;
  messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "result" as const,
      content: [],
      rawSource: msg,
      seq,
      extraFields: resultExtraFields,
      resultData: {
        subtype: msg.subtype,
        isError: msg.is_error,
        result: msg.result,
        numTurns: msg.num_turns,
        durationMs: msg.duration_ms,
        durationApiMs: msg.duration_api_ms,
        totalCostUsd: msg.total_cost_usd,
        usage: msg.usage,
        modelUsage: msg.model_usage,
        permissionDenials: msg.permission_denials,
        stopReason: msg.stop_reason,
        errors: msg.errors,
        endReason: msg.end_reason,
        apiError: msg.api_error,
        apiErrorType: msg.api_error_type,
        apiErrorCode: msg.api_error_code,
        deferredToolUse: msg.deferred_tool_use ?? undefined,
        startupFailureReason: msg.startup_failure_reason,
        invalidConfigFile: msg.invalid_config_file ?? undefined,
      },
    }),
  );
  return msg.is_error ? cancelPendingFileEdits(b, t) : t;
}

function resolveStreamingRow(
  s: SessionState,
  rowBase: number | null,
  parentToolUseId?: string,
): number {
  const classification = classifyBase(s, rowBase);
  if (classification === "none") return -1;
  // A nested row rebuilt after a cut retains the published origin so later
  // events can still address it. Unloaded targets with no rebuilt row are ignored.
  for (let i = s.messages.length - 1; i >= 0; i--) {
    const row = s.messages[i]!;
    if (row.type !== "assistant" || row.originSeq !== rowBase) continue;
    if (
      !row.streaming ||
      row.parentToolUseId !== (parentToolUseId || undefined)
    )
      throw new Error(
        `Invalid streaming assistant row for row_base ${rowBase}`,
      );
    return i;
  }
  if (classification === "inside")
    throw new Error(`Missing assistant row for row_base ${rowBase}`);
  return -1;
}

function insertBeforeStreaming(
  b: WriteBatch,
  s: SessionState,
  msg: DisplayMessage,
  rowBase: number | undefined,
): DisplayMessage[] {
  const i = resolveStreamingRow(
    s,
    rowBase ?? null,
    msg.parentToolUseId ?? undefined,
  );
  const result = b.array(s.messages);
  if (i >= 0) result.splice(i, 0, msg);
  else result.push(msg);
  return result;
}

function openStreamingRow(
  b: WriteBatch,
  s: SessionState,
  rowBase: number,
  seq: number | undefined,
  parentToolUseId?: string,
  ts?: number,
): number {
  const parent = parentToolUseId || undefined;
  if (
    s.streamingMessageCount > 0 &&
    s.messages.some(
      (row) =>
        row.type === "assistant" &&
        row.streaming &&
        row.parentToolUseId === parent,
    )
  )
    throw new Error(
      `Cannot open assistant row ${rowBase} while its scope is streaming`,
    );
  const placeholder = b.adopt<DisplayMessage>({
    id: mintMessageId(s, "streaming", seq),
    type: "assistant",
    originSeq: rowBase,
    content: [],
    blockIds: b.adopt([]),
    streaming: true,
    nextCreationOrder: 0,
    parentToolUseId: parent,
    ts,
  });
  s.messages = b.array(s.messages);
  s.messages.push(placeholder);
  s.streamingMessageCount++;
  return s.messages.length - 1;
}

// ---------------------------------------------------------------------------
// Item-based protocol handlers (item/started, item/delta, item/completed,
// item/result, turn/stop) — new event types that carry IDs instead of indices.
// ---------------------------------------------------------------------------

function tryParseJson(text: string): Record<string, unknown> {
  if (!text) return {};
  try {
    return JSON.parse(text) as Record<string, unknown>;
  } catch {
    return {};
  }
}

export function invalidateUndoPreviewIn(b: WriteBatch, task: SessionState) {
  const pending = task.undoPending;
  if (!pending || pending.kind === "stale" || pending.kind === "applying")
    return task;
  const t = b.object(task);
  t.undoPending = {
    kind: "stale",
    anchor: pending.anchor,
    retainsPrompt: pending.retainsPrompt,
    shown: pending.kind === "requesting" ? pending.shown : pending,
  };
  return t;
}

export function patchHistoryEventIn(
  b: WriteBatch,
  s: SessionState,
  event: AgnosticEvent & { history_boundary?: HistoryBoundary },
  seq: number,
  invalidatePreview: boolean,
): SessionState {
  const boundary =
    event.type === "cydo/event_patch" ? event.boundary : event.history_boundary;
  const isUserBoundary =
    !boundary ||
    boundary.kind === "user" ||
    boundary.kind === "provisional_user";
  const expectedType = isUserBoundary ? "user" : "assistant";
  let message: DisplayMessage | undefined;
  let messageIndex = -1;
  for (let i = s.messages.length - 1; i >= 0; i--) {
    const candidate = s.messages[i]!;
    if (
      candidate.type === expectedType &&
      (candidate.seq === seq ||
        (Array.isArray(candidate.seq) && candidate.seq.includes(seq)))
    ) {
      message = candidate;
      messageIndex = i;
      break;
    }
  }
  if (!message)
    throw new Error(`History replacement matched 0 messages at seq ${seq}`);
  const raw = Array.isArray(message.rawSource)
    ? message.rawSource
    : [message.rawSource];
  const seqs = Array.isArray(message.seq) ? message.seq : [message.seq];
  let rawIndex = -1;
  let rawMatches = 0;
  for (let i = 0; i < seqs.length; i++) {
    if (seqs[i] === seq) {
      rawIndex = i;
      rawMatches++;
    }
  }
  if (rawMatches !== 1)
    throw new Error(
      `History replacement matched ${rawMatches} raw contributions at seq ${seq}`,
    );
  const existing = (s.replacementEvents.get(seq) ??
    message.originalUserEvent ??
    raw[rawIndex]) as (ItemStartedEvent | TurnStopEvent) & {
    native_uuid_ambiguous?: boolean;
  };
  const existingMatchesBoundary = isUserBoundary
    ? existing.type === "item/started" && existing.item_type === "user_message"
    : existing.type === "turn/stop";
  if (!existingMatchesBoundary)
    throw new Error(
      "Replacement target identity does not match history boundary",
    );
  if (event.type === "cydo/event_patch") {
    const patched = { ...existing };
    if (event.boundary) patched.history_boundary = event.boundary;
    else delete patched.history_boundary;
    if (event.native_uuid_ambiguous) patched.native_uuid_ambiguous = true;
    else delete patched.native_uuid_ambiguous;
    if (event.isCompactSummary) {
      if (
        patched.type !== "item/started" ||
        patched.parent_tool_use_id ||
        patched.is_sidechain ||
        patched.pending
      )
        throw new Error("Compact summary patch requires a root user message");
      patched.isCompactSummary = true;
    }
    event = patched;
  }
  const eventMatchesBoundary = isUserBoundary
    ? event.type === "item/started" && event.item_type === "user_message"
    : event.type === "turn/stop";
  if (!eventMatchesBoundary)
    throw new Error(
      "Replacement event identity does not match history boundary",
    );
  if (
    existing.type === "item/started" &&
    event.type === "item/started" &&
    existing.item_id !== event.item_id
  )
    throw new Error("Replacement target item identity does not match");
  if (
    existing.type === "turn/stop" &&
    event.type === "turn/stop" &&
    existing.uuid !== event.uuid
  )
    throw new Error("Replacement target turn identity does not match");
  const t = b.object(s);
  t.replacementEvents = b.map(t.replacementEvents);
  t.replacementEvents.set(seq, event);
  if (event.type === "item/started") {
    const fields = userPatchFields(event);
    if (message.isCompactSummary !== fields.isCompactSummary) {
      t.messages = b.array(t.messages);
      t.messages[messageIndex] = { ...message, ...fields };
    }
  }
  return invalidatePreview ? invalidateUndoPreviewIn(b, t) : t;
}

function userPatchFields(event: ItemStartedEvent) {
  return { isCompactSummary: event.isCompactSummary || undefined };
}

function reduceItemStartedUserMessage(
  b: WriteBatch,
  s: SessionState,
  event: ItemStartedEvent,
  seq: number | undefined,
  ts: number | undefined,
  base: number | null,
  rowBase: number | undefined,
  echoPending: true | undefined,
): SessionState {
  const { local_command_recovery: localCommandRecovery, ...displayEvent } =
    event;
  const source = localCommandRecovery
    ? { rawSource: displayEvent, originalUserEvent: event }
    : { rawSource: event };
  const content = event.content ?? [];
  const blocks =
    content.length > 0 ? content : [{ type: "text" as const, text: "" }];

  const displayBlocks = blocks as AssistantContentBlock[];
  const eventNonce = event.browser_nonce;
  const eventCydoMeta = event.meta;
  let state =
    classifyBase(s, base) === "outside"
      ? dropOutlinePrefix(b, s, "origin", base!, true)
      : s;
  const scope = {
    parent: event.parent_tool_use_id,
    sidechain: event.is_sidechain,
  };
  if (
    isUserEcho(event) &&
    event.is_sidechain &&
    s.messages.some(
      (row) =>
        row.storedUser &&
        isRootSubmissionClaim(
          historyUserIdentity(row),
          event,
          s.sessionInfo?.agent ?? s.driver,
        ),
    )
  )
    throw new Error("Sidechain echo claims a root submission");

  const target = resolveUserRow(
    s,
    base,
    (row) =>
      sameUserScope(historyUserIdentity(row), scope) &&
      (!echoPending || row.pending === true),
    "user message for echo",
  );
  if (target) {
    state = b.object(state);
    state.messages = b.array(state.messages);
    state.messages.splice(target.index, 1);
  }
  const reconciled = target?.row;
  const displacedPlaceholder = event.is_replay ? reconciled : undefined;

  // The echo inherits the render identity of the single row it reconciles.
  state = b.object(state);
  const id = reconciled?.id ?? mintMessageId(state, "user-echo", seq);
  if (event.pending) {
    const echoMsg = b.adopt<DisplayMessage>({
      id,
      type: "user" as const,
      content: displayBlocks,
      ackState: 3,
      pending: true,
      isSidechain: event.is_sidechain,
      isSynthetic: event.is_synthetic || undefined,
      nativeOrigin: event.native_origin,
      localCommandRecovery,
      isMeta: event.is_meta || undefined,
      metaKinds: event.meta_kinds,
      isSteering: event.is_steering || undefined,
      ...userPatchFields(event),
      parentToolUseId: event.parent_tool_use_id,
      extraFields: mergeExtras(getExtras(event), contentExtras(content)),
      ...source,
      seq,
      uuid: event.uuid,
      nativeId: event.uuid,
      originSeq: seq,
      storedUser: true,
      nonce: eventNonce,
      nativeSubmissionUuid: event.native_submission_uuid,
      correlationId: event.correlation_id,
      cydoMetas: eventCydoMeta,
      ts,
    });
    if (event.is_meta) {
      state.messages = b.array(state.messages);
      state.messages.push(echoMsg);
    } else {
      state.messages = insertBeforeStreaming(b, state, echoMsg, rowBase);
    }
    return state;
  }

  const echoMsg = b.adopt<DisplayMessage>({
    id,
    type: "user" as const,
    content: displayBlocks,
    isSidechain: event.is_sidechain,
    isSynthetic: event.is_synthetic || undefined,
    nativeOrigin: event.native_origin ?? reconciled?.nativeOrigin,
    localCommandRecovery,
    isMeta: event.is_meta || undefined,
    metaKinds: event.meta_kinds,
    isSteering:
      event.is_steering || displacedPlaceholder?.isSteering || undefined,
    ...userPatchFields(event),
    parentToolUseId: event.parent_tool_use_id,
    extraFields: mergeExtras(getExtras(event), contentExtras(content)),
    ...source,
    seq,
    uuid: event.uuid,
    nativeId: event.uuid,
    originSeq: seq,
    storedUser: true,
    nonce: eventNonce ?? (event.is_replay ? undefined : reconciled?.nonce),
    cydoMetas: reconciled?.cydoMetas ?? eventCydoMeta,
    nativeSubmissionUuid:
      event.native_submission_uuid ?? reconciled?.nativeSubmissionUuid,
    correlationId: event.correlation_id ?? reconciled?.correlationId,
    removed: displacedPlaceholder?.removed,
    ts,
  });
  if (echoPending) {
    // The agent echoes a replayed user message as soon as it consumes it —
    // that only proves submission to the harness, not that the LLM has seen
    // it. Keep the "submitted" presentation; assistant output promotes it
    // (reduceItemStarted) once the request demonstrably reached the model.
    echoMsg.ackState = 3;
    echoMsg.pending = true;
    echoMsg.echoPending = true;
  }

  if (event.is_meta) {
    state.messages = b.array(state.messages);
    state.messages.push(echoMsg);
  } else {
    state.messages = insertBeforeStreaming(b, state, echoMsg, rowBase);
  }

  return state;
}

/// A queue confirmation reported what became of a previously displayed user
/// message: consumed as a steering injection, consumed as a turn opener,
/// removed without being consumed, or cancelled (withdrawn by CyDo).
///
/// A cancelled message never reached the conversation: drop its bubble. The
/// un-send that cancels it reloads the task, so the pre-reload draft snapshot
/// returns its text to the composer.
///
/// When the confirmation targets a provisional enqueue-emitted bubble
/// (identity "enqueue-N") consumed as a turn opener with a distinct native identity, the canonical
/// echo message follows in the same stream — drop the provisional bubble.
/// Otherwise upgrade the bubble in place: clear the pending presentation and
/// apply the consumption classification.
function reduceUserMessageConsumed(
  b: WriteBatch,
  s: SessionState,
  event: UserMessageConsumedEvent,
  base: number | null,
): SessionState {
  const replacesEnqueue =
    event.consumed_as === "turn_start" &&
    !!event.native_uuid &&
    event.native_uuid !== event.uuid;
  if (classifyBase(s, base) === "outside") {
    return event.consumed_as === "cancelled" ||
      (replacesEnqueue && event.uuid.startsWith("enqueue-"))
      ? dropOutlinePrefix(b, s, "origin", base!, true)
      : event.native_origin != null
        ? applyOutlinePrefixUserOrigin(
            b,
            s,
            base!,
            event.native_origin,
            event.consumed_as === "steering",
          )
        : s;
  }
  const resolved = resolveUserRow(
    s,
    base,
    (row) => matchesHistoryConsumption(historyUserIdentity(row), event),
    "user message for consumption",
  );
  if (!resolved) return s;
  const { index: idx, row: target } = resolved;
  const t = b.object(s);
  t.messages = b.array(t.messages);
  if (
    event.consumed_as === "cancelled" ||
    (replacesEnqueue && target.uuid?.startsWith("enqueue-"))
  ) {
    t.messages.splice(idx, 1);
    return t;
  }
  const upgraded = b.object(target);
  t.messages[idx] = upgraded;
  upgraded.pending = undefined;
  upgraded.ackState = undefined;
  upgraded.echoPending = undefined;
  upgraded.nativeOrigin = event.native_origin ?? upgraded.nativeOrigin;
  if (upgraded.isProvisional) {
    if (event.native_uuid) upgraded.expectedNativeUuid = event.native_uuid;
    else {
      upgraded.isProvisional = undefined;
      upgraded.expectedNativeUuid = undefined;
    }
  }
  if (event.consumed_as === "steering") {
    upgraded.isSteering = true;
    upgraded.nativeSubmissionUuid = event.native_uuid;
  } else if (event.consumed_as === "removed") upgraded.removed = true;
  return t;
}

export const supportedItemTypes: ReadonlySet<string> = new Set([
  "text",
  "thinking",
  "tool_use",
  "unrecognized",
  "user_message",
]);

export function resultTargetBlock(
  s: SessionState,
  itemId: string,
): Block | undefined {
  return s.blocks.get(s.itemIdMap.get(itemId) ?? itemId);
}

function applyAsk(
  block: Block,
  event: ItemStartedEvent | ItemCompletedEvent | ItemResultEvent,
  ask: HistoryReferences["ask"],
): void {
  if (!isAskBlock(block)) {
    if (ask !== undefined)
      throw new Error(`Unexpected ask for item ${block.itemId}`);
    return;
  }
  if (event.type !== "item/result") {
    if (event.input != null) {
      block.input = event.input;
      block.ask = ask;
    }
    return;
  }
  const questions = block.ask?.questions;
  if ((!event.is_error && questions != null) !== (ask !== undefined))
    throw new Error(`Unexpected ask answers for item ${block.itemId}`);
  if (questions != null)
    block.ask = { questions, answers: ask?.answers, comment: ask?.comment };
}

function reduceItemStarted(
  b: WriteBatch,
  s: SessionState,
  event: ItemStartedEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
): SessionState {
  const base = refs?.base;
  if (event.item_type === "user_message") {
    return reduceItemStartedUserMessage(
      b,
      s,
      event,
      seq,
      ts,
      base ?? null,
      refs?.rowBase as number | undefined,
      refs?.echoPending,
    );
  }
  const rowBase = refs!.rowBase as number;

  const confirmedBases = refs?.confirmedBases;
  const origins = confirmedBases && indexUserRows(s.messages);
  for (const origin of confirmedBases ?? []) {
    const target = resolveUserRow(
      s,
      origin,
      (row) => row.pending === true && row.echoPending === true,
      "pending user echo",
      origins,
    );
    if (!target) continue;
    s = b.object(s);
    s.messages = b.array(s.messages);
    const promoted = b.object(target.row);
    s.messages[target.index] = promoted;
    promoted.echoPending = undefined;
    promoted.pending = undefined;
    promoted.ackState = undefined;
  }

  const state = b.object(s);
  if (typeof base === "number" && classifyBase(s, base) === "outside") return s;
  const parent = event.parent_tool_use_id;
  let msgIdx =
    rowBase === seq ? -1 : resolveStreamingRow(state, rowBase, parent);
  if (msgIdx < 0) msgIdx = openStreamingRow(b, state, rowBase, seq, parent, ts);
  state.messages = b.array(state.messages);
  const msg = b.object(state.messages[msgIdx]!);
  state.messages[msgIdx] = msg;
  if (event.uuid) msg.nativeId = event.uuid;

  // Block keys must be globally unique. Item IDs (e.g. "cc-block-0") are only
  // unique within a turn, so scope them with the message ID.
  const blockKey = itemBlockKey(msg.id, event.item_id);
  const existingBlock = state.blocks.get(blockKey);
  if (typeof base === "number")
    assertOrigin(
      existingBlock?.originSeq,
      base,
      `duplicate item ${event.item_id}`,
    );
  else if (existingBlock)
    throw new Error(`Duplicate item ${event.item_id} without a history base`);

  appendRawSource(b, msg, event, seq);

  if (state.itemIdMap.get(event.item_id) !== blockKey) {
    state.itemIdMap = b.map(state.itemIdMap);
    state.itemIdMap.set(event.item_id, blockKey);
  }
  const extras = mergeExtras(getExtras(event), contentExtras(event.content));
  if (typeof base === "number") {
    if (extras || event.input != null || refs?.ask !== undefined) {
      const existing = b.object(existingBlock!);
      existing.extras = mergeExtras(existing.extras, extras);
      applyAsk(existing, event, refs?.ask);
      state.blocks = b.map(state.blocks);
      state.blocks.set(blockKey, existing);
    }
    return state;
  }

  const creationOrder = msg.nextCreationOrder ?? 0;
  msg.nextCreationOrder = creationOrder + 1;
  const blockType =
    event.item_type === "text" ||
    event.item_type === "thinking" ||
    event.item_type === "tool_use" ||
    event.item_type === "unrecognized" ||
    event.item_type === "user_message"
      ? event.item_type
      : "other";
  const driver = s.sessionInfo?.agent ?? s.configuredDriver;
  const block = b.adopt<Block>({
    itemId: event.item_id,
    isSidechain: event.is_sidechain,
    originSeq: seq,
    ...(blockType === "other"
      ? { type: blockType, itemType: event.item_type }
      : { type: blockType }),
    extras,
    text: event.text ?? "",
    name: event.name,
    toolServer: event.tool_server,
    toolSource: event.tool_source,
    driver,
    input: event.input,
    completed: false,
    creationOrder,
  });

  applyAsk(block, event, refs?.ask);
  msg.blockIds = msg.blockIds ? b.array(msg.blockIds) : b.adopt([]);
  msg.blockIds.push(blockKey);
  state.blocks = b.map(state.blocks);
  state.blocks.set(blockKey, block);

  if (event.item_type === "tool_use") {
    if (
      toolIs(event.name ?? "", driver, event.tool_server, "codex/fileChange")
    ) {
      const rawForEdits =
        event.input != null ? { params: { item: event.input } } : undefined;
      const edits = buildEditsFromCodexFileChangeEvent(
        rawForEdits,
        event.item_id,
        msg.id,
        "pending",
      );
      appendTrackedEdits(b, state, edits);
    } else if (
      toolIs(event.name ?? "", driver, event.tool_server, "codex/apply_patch")
    ) {
      const edits = buildEditsFromApplyPatchInput(
        (block.input ?? {}) as Record<string, unknown>,
        event.item_id,
        msg.id,
        "pending",
      );
      appendTrackedEdits(b, state, edits);
    }
  }

  return state;
}

function reduceItemDelta(
  b: WriteBatch,
  s: SessionState,
  event: ItemDeltaEvent,
  base: number | null,
): SessionState {
  const target = resolveItemBase(s, event.item_id, base);
  if (target === undefined) return s;
  const { blockKey, block } = target;

  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  const updated = b.object(block);
  t.blocks.set(blockKey, updated);
  if (event.delta_type === "output_delta") {
    updated.output = (updated.output ?? "") + event.content;
  } else if (event.delta_type === "stdin_delta") {
    updated.stdin = (updated.stdin ?? "") + event.content;
  } else {
    updated.text += event.content;
  }

  return t;
}

function appendItemRawSource(
  b: WriteBatch,
  t: SessionState,
  blockKey: string,
  event: unknown,
  seq?: number,
): void {
  const messages = t.messages;
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i]!;
    if (m.blockIds?.includes(blockKey)) {
      t.messages = b.array(messages);
      const updatedMsg = b.object(m);
      t.messages[i] = updatedMsg;
      appendRawSource(b, updatedMsg, event, seq);
      return;
    }
  }
}

function reduceItemCompleted(
  b: WriteBatch,
  s: SessionState,
  event: ItemCompletedEvent,
  refs: HistoryReferences,
  seq?: number,
): SessionState {
  const target = resolveItemBase(s, event.item_id, refs.base as number | null);
  if (target === undefined) return s;
  const { blockKey, block } = target;

  const isToolUse = block.type === "tool_use";
  const input = isToolUse ? (event.input ?? block.input) : undefined;
  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  const updated = b.object(block);
  t.blocks.set(blockKey, updated);
  updated.completed = true;
  if (event.text !== undefined) updated.text = event.text;
  if (event.is_narration) updated.narration = true;
  updated.extras = mergeExtras(block.extras, getExtras(event));
  if (isToolUse) updated.input = input;
  applyAsk(updated, event, refs.ask);

  appendItemRawSource(b, t, blockKey, event, seq);

  if (isToolUse) {
    updateEditStatusByToolUseId(
      b,
      t,
      event.item_id,
      event.is_error ? "cancelled" : "applied",
    );
  }
  return t;
}

function reduceItemAbandoned(
  b: WriteBatch,
  s: SessionState,
  event: ItemAbandonedEvent,
  base: number | null,
): SessionState {
  if (classifyBase(s, base) === "outside")
    return dropOutlinePrefix(b, s, "origin", base!);
  const target = resolveItemBase(s, event.item_id, base);
  if (target === undefined) return s;
  const { blockKey } = target;
  const index = findBlockMessageIndex(s.messages, blockKey);
  const message = s.messages[index];
  if (message?.parentToolUseId)
    throw new Error(`Nested item abandonment for ${event.item_id}`);

  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  t.blocks.delete(blockKey);
  t.itemIdMap = b.map(t.itemIdMap);
  t.itemIdMap.delete(event.item_id);
  if (message) {
    t.messages = b.array(t.messages);
    const blockIds = message.blockIds!.filter((id) => id !== blockKey);
    if (blockIds.length > 0) {
      const updated = b.object(message);
      t.messages[index] = updated;
      updated.blockIds = b.adopt(blockIds);
    } else {
      t.messages.splice(index, 1);
      if (message.type === "assistant" && message.streaming)
        t.streamingMessageCount--;
    }
  }
  return t;
}

function reduceItemDenied(
  b: WriteBatch,
  s: SessionState,
  event: ItemDeniedEvent,
  base: number | null,
): SessionState {
  const target = resolveItemBase(s, event.item_id, base);
  if (target === undefined) return s;
  const { blockKey, block } = target;

  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  const updated = b.object(block);
  t.blocks.set(blockKey, updated);
  updated.denial = { by: event.by, reason: event.reason };
  return t;
}

function reduceItemPermission(
  b: WriteBatch,
  s: SessionState,
  event: ItemPermissionEvent,
  base: number | null,
  seq?: number,
): SessionState {
  const target = resolveItemBase(s, event.item_id, base);
  if (target === undefined) return s;
  const { blockKey, block } = target;

  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  const updated = b.object(block);
  t.blocks.set(blockKey, updated);
  updated.permission = event.stage;
  const i = findBlockMessageIndex(t.messages, blockKey);
  if (i >= 0) {
    t.messages = b.array(t.messages);
    const updatedMsg = b.object(t.messages[i]!);
    t.messages[i] = updatedMsg;
    appendRawSource(b, updatedMsg, event, seq);
  }
  return t;
}

function findBlockMessageIndex(
  messages: DisplayMessage[],
  blockKey: string,
): number {
  for (let i = messages.length - 1; i >= 0; i--) {
    if (messages[i]!.blockIds?.includes(blockKey)) return i;
  }
  return -1;
}

function isDisplayedContext(event: AgentContextEvent): boolean {
  return event.kind === "model_context" && event.category !== "queued_command";
}

function reduceAgentContext(
  b: WriteBatch,
  s: SessionState,
  event: AgentContextEvent,
  seq: number | undefined,
  refs: HistoryReferences,
): SessionState {
  const ownerIndex = contextTargetIndex(s, event.owner, refs.base as number);
  const anchorIndex = event.setup_anchor
    ? contextTargetIndex(
        s,
        { kind: "message", id: event.setup_anchor },
        refs.anchorBase as number,
      )
    : -1;
  const setupIndex = isDisplayedContext(event) ? anchorIndex : -1;
  if (ownerIndex < 0 && setupIndex < 0) return s;
  const t = b.object(s);
  t.messages = b.array(t.messages);
  if (ownerIndex >= 0) {
    const message = b.object(t.messages[ownerIndex]!);
    t.messages[ownerIndex] = message;
    appendRawSource(b, message, event, seq);
    if (isDisplayedContext(event) && !event.setup_anchor) {
      if (event.owner.kind === "tool") {
        const blockKey = t.itemIdMap.get(event.owner.id)!;
        const ownerBlock = t.blocks.get(blockKey) as Extract<
          Block,
          { type: "tool_use" }
        >;
        const block = b.object(ownerBlock);
        t.blocks = b.map(t.blocks);
        t.blocks.set(blockKey, block);
        block.contextRecords = b.array(block.contextRecords ?? []);
        block.contextRecords.push(event);
      } else {
        message.contextRecords = b.array(message.contextRecords ?? []);
        message.contextRecords.push(event);
      }
    }
  }
  if (setupIndex >= 0) {
    const message = b.object(t.messages[setupIndex]!);
    t.messages[setupIndex] = message;
    message.setupContext = b.array(message.setupContext ?? []);
    message.setupContext.push(event);
  }
  return t;
}

function reduceItemResult(
  b: WriteBatch,
  s: SessionState,
  event: ItemResultEvent,
  refs: HistoryReferences,
  seq?: number,
): SessionState {
  const target = resolveItemBase(s, event.item_id, refs.base as number | null);
  if (target === undefined) return s;
  const { blockKey, block } = target;

  const t = b.object(s);
  t.blocks = b.map(t.blocks);
  const updated = b.object(block);
  t.blocks.set(blockKey, updated);
  updated.extras = mergeExtras(
    block.extras,
    mergeExtras(getExtras(event), contentExtras(event.content)),
  );
  applyAsk(updated, event, refs.ask);
  updated.result = {
    toolUseId: event.item_id,
    content: event.content as import("./types").ToolResultContent,
    isError: event.is_error,
    toolResult: event.tool_result,
  };

  appendItemRawSource(b, t, blockKey, event, seq);

  trackResultFileEdits(b, t, [
    {
      tool_use_id: event.item_id,
      content: event.content as import("./types").ToolResultContent,
      is_error: event.is_error,
    },
  ]);
  return t;
}

function reduceTurnDelta(
  b: WriteBatch,
  s: SessionState,
  event: TurnDeltaEvent,
  rowBase: number | null,
  seq?: number,
): SessionState {
  if (event.is_sidechain && classifyBase(s, rowBase) === "outside")
    s = dropOutlinePrefix(b, s, "row", rowBase!);
  const i = resolveStreamingRow(s, rowBase, event.parent_tool_use_id);
  // An empty or pre-window turn may have no streaming row.
  if (i < 0) return s;
  const t = b.object(s);
  t.messages = b.array(t.messages);
  const messages = t.messages;
  const updated = b.object(messages[i]!);
  messages[i] = updated;

  // Apply turn-level metadata eagerly.
  if (event.model) updated.model ??= event.model;
  if (event.usage) updated.usage = event.usage;
  if (event.is_sidechain) updated.isSidechain = event.is_sidechain;
  const deltaExtras = getExtras(event);
  updated.extraFields = mergeExtras(updated.extraFields, deltaExtras);
  if (event.uuid) updated.uuid = event.uuid;

  // Attach to rawSource for "View source" → "Raw".
  appendRawSource(b, updated, event, seq);

  return t;
}

function reduceTurnStop(
  b: WriteBatch,
  s: SessionState,
  event: TurnStopEvent,
  rowBase: number | null,
  seq?: number,
): SessionState {
  if (event.is_sidechain && classifyBase(s, rowBase) === "outside")
    s = dropOutlinePrefix(b, s, "row", rowBase!);
  const i = resolveStreamingRow(s, rowBase, event.parent_tool_use_id);
  // Claude may abandon every block or end an empty retry.
  if (i < 0) return s;
  const t = b.object(s);
  t.messages = b.array(t.messages);
  const messages = t.messages;
  const updated = b.object(messages[i]!);
  messages[i] = updated;

  // Apply metadata if present (history path where no turn/delta preceded).
  // ??= guards prevent overwriting values already set by turn/delta.
  if (event.model) updated.model ??= event.model;
  if (event.usage) updated.usage ??= event.usage;
  if (event.is_sidechain) updated.isSidechain = event.is_sidechain;
  const stopExtras = getExtras(event);
  updated.extraFields = mergeExtras(stopExtras, updated.extraFields);
  if (updated.nativeId !== undefined && updated.nativeId !== event.uuid)
    throw new Error("Assistant stop disagrees with its native identity");
  updated.nativeId = event.uuid;
  if (event.uuid) updated.uuid ??= event.uuid;

  // Always append to rawSource — every raw Claude Code event that
  // contributes to the message should be visible via "View source" → "Raw".
  appendRawSource(b, updated, event, seq);

  updated.streaming = false;
  t.streamingMessageCount--;

  // Closing the row finalizes item content. A tool settles only with its item/result.
  let blocksChanged = false;
  for (const itemId of updated.blockIds ?? []) {
    const block = t.blocks.get(itemId);
    if (block && !block.completed) {
      if (!blocksChanged) {
        t.blocks = b.map(t.blocks);
        blocksChanged = true;
      }
      const complete = b.object(block);
      t.blocks.set(itemId, complete);
      complete.completed = true;
    }
  }

  return t;
}

function reduceStderr(
  b: WriteBatch,
  s: SessionState,
  event: StderrMessage,
  seq?: number,
): SessionState {
  if (s.lastStderrRowId !== undefined) {
    let index = s.messages.length - 1;
    while (index >= 0 && s.messages[index]!.id !== s.lastStderrRowId) index--;
    const lastMessage = s.messages[index];
    if (lastMessage?.type !== "system" || lastMessage.subtype !== "stderr")
      throw new Error("Previous root stderr has no stderr row");
    const t = b.object(s);
    t.messages = b.array(t.messages);
    const messages = t.messages;
    const updated = b.object(lastMessage);
    const priorText = updated.content
      .filter(
        (block): block is { type: "text"; text: string } =>
          block.type === "text",
      )
      .map((block) => block.text)
      .join("\n");
    updated.content = [
      {
        type: "text" as const,
        text: priorText.length > 0 ? `${priorText}\n${event.text}` : event.text,
      },
    ];
    appendRawSource(b, updated, event, seq);
    messages[index] = updated;
    return t;
  }

  const t = b.object(s);
  const id = mintMessageId(t, "stderr", seq);
  t.lastStderrRowId = id;
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id,
      type: "system" as const,
      subtype: "stderr" as const,
      content: [{ type: "text" as const, text: event.text }],
      rawSource: event,
      seq,
    }),
  );
  return t;
}

function reduceExit(b: WriteBatch, s: SessionState): SessionState {
  // Backend owns alive/resumable via tasks_list; nothing to update here.
  if (s.sessionStatus !== null || s.turnWorking) {
    s = b.object(s);
    s.sessionStatus = null;
    s.compactOutputChars = null;
    s.turnWorking = false;
  }
  return cancelPendingFileEdits(b, s);
}

/** The agent withdrew responses it had delivered: keep them, marked as
 *  retracted, and show its notice. A response is one assistant message; the
 *  agent names it by the uuid of each of its parts, the last of which the
 *  message carries. */
function reduceTurnRetracted(
  b: WriteBatch,
  s: SessionState,
  msg: Extract<AgnosticEvent, { type: "turn/retracted" }>,
  rowBase: number | null,
  seq?: number,
  ts?: number,
): SessionState {
  const uuids = new Set(msg.uuids);
  let t = s;
  for (let i = 0; i < s.messages.length; i++) {
    const message = s.messages[i]!;
    if (
      message.type !== "assistant" ||
      message.uuid === undefined ||
      !uuids.has(message.uuid) ||
      message.retracted
    )
      continue;
    t = b.object(t);
    t.messages = b.array(t.messages);
    const updated = b.object(message);
    t.messages[i] = updated;
    updated.retracted = true;
  }
  return reduceTaskDiagnostic(b, t, msg.notice, rowBase, seq, ts);
}

function reduceTaskDiagnostic(
  b: WriteBatch,
  s: SessionState,
  msg: Extract<
    AgnosticEvent,
    { type: "cydo/task_diagnostic" | "agent/notice" }
  >,
  rowBase: number | null,
  seq?: number,
  ts?: number,
): SessionState {
  const noticeUuid = msg.type === "agent/notice" ? msg.uuid : undefined;
  const hookOutput =
    msg.type === "agent/notice" && msg.collapsible
      ? { stdout: msg.stdout, stderr: msg.stderr, output: msg.output }
      : undefined;
  const i = resolveStreamingRow(s, rowBase);
  if (i < 0 && rowBase !== null) return s;
  if (i >= 0) {
    const t = b.object(s);
    t.messages = b.array(t.messages);
    const messages = t.messages;
    const updated = b.object(messages[i]!);
    messages[i] = updated;
    appendRawSource(b, updated, msg, seq);
    if (noticeUuid) {
      updated.noticeOrigins = updated.noticeOrigins
        ? b.map(updated.noticeOrigins)
        : b.adopt(new Map());
      updated.noticeOrigins.set(noticeUuid, seq);
    }
    const creationOrder = updated.nextCreationOrder ?? 0;
    updated.nextCreationOrder = creationOrder + 1;
    const itemId = mintMessageId(t, "diagnostic", seq);
    t.blocks = b.map(t.blocks);
    t.blocks.set(
      itemId,
      b.adopt({
        itemId,
        type: "diagnostic",
        text: msg.body,
        severity: msg.severity,
        subject: msg.subject,
        hookOutput,
        completed: false,
        creationOrder,
      }),
    );
    updated.blockIds = updated.blockIds
      ? b.array(updated.blockIds)
      : b.adopt([]);
    updated.blockIds.push(itemId);
    return t;
  }
  const t = b.object(s);
  t.messages = b.array(t.messages);
  t.messages.push(
    b.adopt<DisplayMessage>({
      id: mintMessageId(t, "task-diagnostic", seq),
      type: "diagnostic",
      content: [{ type: "text", text: msg.body }],
      diagnostic: {
        severity: msg.severity,
        subject: msg.subject,
        hookOutput,
      },
      nativeId: noticeUuid,
      originSeq: seq,
      rawSource: msg,
      seq,
      ts,
    }),
  );
  return t;
}

// ---------------------------------------------------------------------------
// Top-level dispatcher: routes to individual reducers
// ---------------------------------------------------------------------------

export function beginStoredFrame(
  b: WriteBatch,
  s: SessionState,
  seq: number | undefined,
): SessionState {
  if (seq === undefined || s.lastStderrRowId === undefined) return s;
  const next = b.object(s);
  next.lastStderrRowId = undefined;
  return next;
}

export function reduceMessageIn(
  b: WriteBatch,
  s: SessionState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
  skip = false,
): SessionState {
  validateHistoryReferences(msg, seq, refs);
  if (skip) return s;
  const state = msg.type === "process/stderr" ? s : beginStoredFrame(b, s, seq);
  return reduceEvent(b, state, msg, seq, ts, refs);
}

function reduceEvent(
  b: WriteBatch,
  s: SessionState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
): SessionState {
  switch (msg.type) {
    case "agent/context":
      return reduceAgentContext(b, s, msg, seq, refs!);
    case "agent/notice":
    case "cydo/task_diagnostic":
      return reduceTaskDiagnostic(
        b,
        s,
        msg,
        refs!.rowBase as number | null,
        seq,
        ts,
      );
    case "agent/command_output": {
      const t = b.object(s);
      const id = mintMessageId(t, "command-output", seq);
      t.blocks = b.map(t.blocks);
      t.blocks.set(
        id,
        b.adopt({
          itemId: id,
          type: "command_output",
          text: msg.text,
          completed: true,
          creationOrder: 0,
        }),
      );
      t.messages = b.array(t.messages);
      t.messages.push(
        b.adopt<DisplayMessage>({
          id,
          type: "assistant",
          content: [],
          blockIds: [id],
          nativeId: msg.uuid,
          originSeq: seq,
          rawSource: msg,
          seq,
          ts,
        }),
      );
      return t;
    }
    case "turn/retracted":
      return reduceTurnRetracted(
        b,
        s,
        msg,
        refs!.rowBase as number | null,
        seq,
        ts,
      );
    case "session/init":
      return reduceSystemInit(b, s, msg, seq);

    case "session/metadata":
      return reduceSessionMetadata(b, s, msg, seq);

    case "turn/working": {
      if (s.turnWorking) return s;
      const t = b.object(s);
      t.turnWorking = true;
      return t;
    }

    case "session/status":
      return reduceSystemStatus(b, s, msg, seq);

    case "session/compacted":
      return reduceCompactBoundary(b, s, msg, seq);

    case "task/started":
    case "task/notification":
      return reduceTaskLifecycle(b, s, msg, seq, refs!);

    case "task/updated":
      return reduceTaskUpdated(b, s, msg, refs!.base as number | null, seq);

    case "system":
      return reduceStopHookSummary(b, s, msg, seq);

    case "item/started":
      return reduceItemStarted(b, s, msg, seq, ts, refs);

    case "user_message/consumed":
      return reduceUserMessageConsumed(b, s, msg, refs!.base as number | null);
    case "user_message/origin": {
      const base = refs!.base as number | null;
      if (classifyBase(s, base) === "outside")
        return applyOutlinePrefixUserOrigin(b, s, base!, msg.native_origin);
      const resolved = resolveUserRow(
        s,
        base,
        (row) => row.uuid === msg.uuid,
        "user message for native origin",
      );
      if (!resolved) return s;
      const { index } = resolved;
      const next = b.object(s);
      next.messages = b.array(next.messages);
      const row = b.object(next.messages[index]!);
      row.nativeOrigin = msg.native_origin;
      next.messages[index] = row;
      return next;
    }

    case "item/delta":
      return reduceItemDelta(b, s, msg, refs!.base as number | null);

    case "item/abandoned":
      return reduceItemAbandoned(b, s, msg, refs!.base as number | null);

    case "item/completed":
      return reduceItemCompleted(b, s, msg, refs!, seq);

    case "item/result":
      return reduceItemResult(b, s, msg, refs!, seq);

    case "item/denied":
      return reduceItemDenied(b, s, msg, refs!.base as number | null);

    case "item/permission":
      return reduceItemPermission(b, s, msg, refs!.base as number | null, seq);

    case "turn/delta":
      return reduceTurnDelta(b, s, msg, refs!.rowBase as number | null, seq);

    case "turn/stop":
      return reduceTurnStop(b, s, msg, refs!.rowBase as number | null, seq);

    case "turn/result":
      return reduceResultMessage(
        b,
        s,
        msg,
        refs!.rowBase as number | null,
        seq,
      );

    case "session/summary":
      return reduceSummary(b, s, msg, seq);

    case "session/context_usage": {
      const current = s.contextUsage;
      const usedTokens = msg.used_tokens;
      const contextWindow = msg.context_window;
      const autoCompactTokens = msg.auto_compact_tokens ?? undefined;
      if (usedTokens == null || contextWindow == null) {
        if (current === undefined) return s;
        const t = b.object(s);
        delete t.contextUsage;
        return t;
      }
      if (
        current?.usedTokens === usedTokens &&
        current.contextWindow === contextWindow &&
        current.autoCompactTokens === autoCompactTokens &&
        current.seq === seq
      )
        return s;
      const t = b.object(s);
      t.contextUsage = {
        usedTokens,
        contextWindow,
        autoCompactTokens,
        event: msg,
        seq,
      };
      return t;
    }

    case "session/cost": {
      if (
        msg.total_cost_usd === undefined ||
        s.totalCost === msg.total_cost_usd
      )
        return s;
      const t = b.object(s);
      t.totalCost = msg.total_cost_usd;
      return t;
    }

    case "session/rate_limit":
      return s;

    case "control/response": {
      const t = b.object(s);
      const id = mintMessageId(t, "control-response", seq);
      t.messages = b.array(t.messages);
      t.messages.push(
        b.adopt<DisplayMessage>({
          id,
          type: "system" as const,
          subtype: "control_response" as const,
          content: [
            {
              type: "text" as const,
              text: `Control response: ${msg.response.subtype ?? "unknown"}`,
            },
          ],
          rawSource: msg,
          seq,
        }),
      );
      return t;
    }

    case "process/exit":
      return reduceExit(b, s);

    case "process/stderr":
      return reduceStderr(b, s, msg, seq);

    case "agent/unrecognized": {
      // If mid-turn, embed in the streaming message to preserve temporal order.
      const rowBase = refs!.rowBase as number | null;
      const streamingMsgIdx = resolveStreamingRow(s, rowBase);
      if (streamingMsgIdx < 0 && rowBase !== null) return s;
      if (streamingMsgIdx >= 0) {
        const t = b.object(s);
        t.messages = b.array(t.messages);
        const messages = t.messages;
        const updated = b.object(messages[streamingMsgIdx]!);
        messages[streamingMsgIdx] = updated;
        const creationOrder = updated.nextCreationOrder ?? 0;
        updated.nextCreationOrder = creationOrder + 1;

        const itemId = mintMessageId(t, "unrecognized", seq);
        const block: Block = {
          itemId,
          type: "unrecognized",
          text: msg.reason,
          completed: false,
          creationOrder,
        };
        updated.blockIds = updated.blockIds
          ? b.array(updated.blockIds)
          : b.adopt([]);
        updated.blockIds.push(itemId);
        appendRawSource(b, updated, msg, seq);

        t.blocks = b.map(t.blocks);
        t.blocks.set(itemId, b.adopt(block));
        return t;
      }
      // No streaming message — top-level system message.
      return reduceParseError(
        b,
        s,
        "Unrecognized agent data",
        msg.reason,
        msg,
        false,
        seq,
      );
    }

    case "cydo/task_waiting": {
      const t = b.object(s);
      t.messages = b.adopt(
        s.messages.filter((m) => m.subtype !== "task_waiting"),
      );
      const { batches, questions, queued_events } = msg.waiting;
      if (batches.length || questions.length || queued_events)
        t.messages.push(
          b.adopt<DisplayMessage>({
            id: "task-waiting",
            type: "system",
            subtype: "task_waiting",
            content: [],
            rawSource: msg,
            seq,
          }),
        );
      return t;
    }

    case "cydo/item_enriched":
      return reduceItemEnriched(b, s, msg, refs!.base as number | null, seq);

    default:
      return reduceParseError(
        b,
        s,
        "Unknown message type",
        (msg as unknown as Record<string, unknown>).type as string,
        msg,
        true,
        seq,
      );
  }
}

function reduceItemEnriched(
  b: WriteBatch,
  s: SessionState,
  event: CydoItemEnrichedEvent,
  base: number | null,
  seq?: number,
): SessionState {
  const { item_id, target_tid, spawned_child, waiting } = event;
  const target = resolveItemBase(s, item_id, base, "tool");
  if (target === undefined) return s;
  const { blockKey } = target;
  if (
    target_tid === undefined &&
    spawned_child === undefined &&
    waiting == null
  ) {
    throw new Error(`Empty enrichment for item ${item_id}`);
  }
  const existing = s.itemEnrichments.get(blockKey);
  if (target_tid !== undefined && existing?.targetTid !== undefined) {
    throw new Error(`Duplicate target task enrichment for item ${item_id}`);
  }
  if (
    spawned_child !== undefined &&
    existing?.spawnedTids?.has(spawned_child.spec_index)
  ) {
    throw new Error(
      `Duplicate spawned child enrichment for item ${item_id} at spec index ${spawned_child.spec_index}`,
    );
  }
  const t = b.object(s);
  t.itemEnrichments = b.map(t.itemEnrichments);
  const enrichment = existing
    ? b.object(existing)
    : b.adopt<ItemEnrichment>({});
  t.itemEnrichments.set(blockKey, enrichment);
  if (target_tid !== undefined) enrichment.targetTid = target_tid;
  if (spawned_child !== undefined) {
    const spawnedTids = enrichment.spawnedTids
      ? b.map(enrichment.spawnedTids)
      : b.adopt(new Map<number, number>());
    spawnedTids.set(spawned_child.spec_index, spawned_child.child_tid);
    enrichment.spawnedTids = spawnedTids;
  }
  if (waiting != null) enrichment.waiting = waiting;
  appendItemRawSource(b, t, blockKey, event, seq);
  return t;
}

export function patchHistoryEvent(
  s: SessionState,
  event: AgnosticEvent & { history_boundary?: HistoryBoundary },
  seq: number,
): SessionState {
  const batch = new WriteBatch();
  const next = patchHistoryEventIn(batch, s, event, seq, true);
  batch.close();
  return next;
}

export function reduceMessage(
  s: SessionState,
  msg: AgnosticEvent,
  seq?: number,
  ts?: number,
  refs?: HistoryReferences,
): SessionState {
  const batch = new WriteBatch();
  const next = reduceMessageIn(batch, s, msg, seq, ts, refs);
  batch.close();
  return next;
}
