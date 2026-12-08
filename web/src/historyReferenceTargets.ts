import type { AgnosticEvent, ItemStartedEvent } from "./protocol";

export type HistoryReferenceKind =
  | "block"
  | "tool"
  | "launcher"
  | "standalone"
  | "run"
  | "user"
  | "canonical"
  | "context"
  | "merge";

interface Target {
  kind: HistoryReferenceKind;
  nullable: boolean;
}

export type HistoryReferenceField =
  | "base"
  | "anchor_base"
  | "launcher_base"
  | "merge_base";

export function isUserEcho(event: AgnosticEvent | undefined): boolean {
  return (
    event?.type === "item/started" &&
    event.item_type === "user_message" &&
    !event.pending &&
    !event.uuid?.startsWith("enqueue-")
  );
}

export function historyReferenceTargets(
  event: AgnosticEvent | "receipt" | undefined,
  lateMember = false,
): Partial<Record<HistoryReferenceField, Target>> {
  if (event === "receipt") return { base: { kind: "user", nullable: true } };

  switch (event?.type) {
    case "item/delta":
    case "item/completed":
    case "item/result":
    case "item/denied":
    case "item/abandoned":
      return { base: { kind: "block", nullable: false } };
    case "item/permission":
      return { base: { kind: "block", nullable: true } };
    case "cydo/item_enriched":
      return { base: { kind: "tool", nullable: false } };
    case "task/started":
      return { base: { kind: "tool", nullable: true } };
    case "task/notification":
      return {
        base: { kind: "standalone", nullable: true },
        launcher_base: { kind: "launcher", nullable: true },
      };
    case "task/updated":
      return { base: { kind: "run", nullable: true } };
    case "item/started":
      if (!isUserEcho(event)) return {};
      return {
        base: lateMember
          ? { kind: "canonical", nullable: false }
          : { kind: "user", nullable: true },
        ...(lateMember && { merge_base: { kind: "merge", nullable: false } }),
      };
    case "user_message/consumed":
      return { base: { kind: "user", nullable: true } };
    case "user_message/merged":
      return { base: { kind: "canonical", nullable: false } };
    case "agent/context":
      return {
        base: {
          kind: event.owner.kind === "tool" ? "tool" : "context",
          nullable: false,
        },
        ...(event.setup_anchor && {
          anchor_base: { kind: "context", nullable: false },
        }),
      };
    default:
      return {};
  }
}

export interface HistoryUserScope {
  parent?: string;
  sidechain?: boolean;
}

export interface HistoryUserIdentity extends HistoryUserScope {
  uuid?: string;
  nonce?: string;
  expectedNative?: string;
  nativeSubmission?: string;
  correlation?: string;
  pending?: boolean;
  provisional?: boolean;
}

export function sameUserScope(
  left: HistoryUserScope,
  right: HistoryUserScope,
): boolean {
  return (
    (left.parent || "") === (right.parent || "") &&
    !!left.sidechain === !!right.sidechain
  );
}

export function isRootHistoryUser(scope: HistoryUserScope): boolean {
  return sameUserScope(scope, {});
}

export function sameHistoryIdentity(
  value?: string,
  identity?: string,
): boolean {
  return !!value && value === identity;
}

export function matchesHistoryReceipt(
  row: HistoryUserIdentity,
  receipt: { nonce?: string; nativeUuid?: string; correlation?: string },
): boolean {
  return (
    row.parent == null &&
    !row.sidechain &&
    (sameHistoryIdentity(row.nonce, receipt.nonce) ||
      sameHistoryIdentity(row.uuid, receipt.nativeUuid) ||
      sameHistoryIdentity(row.nativeSubmission, receipt.nativeUuid) ||
      sameHistoryIdentity(row.correlation, receipt.correlation))
  );
}

export function matchesHistoryConsumption(
  row: HistoryUserIdentity,
  event: { uuid: string; correlation_id?: string },
): boolean {
  return (
    sameHistoryIdentity(row.uuid, event.uuid) ||
    sameHistoryIdentity(row.nonce, event.correlation_id)
  );
}

export function matchesEchoIdentity(
  row: HistoryUserIdentity,
  echo: ItemStartedEvent,
  driver: string | undefined,
): boolean {
  return (
    (!!echo.native_submission_uuid ||
      row.pending === true ||
      row.provisional === true) &&
    (sameHistoryIdentity(row.uuid, echo.native_submission_uuid) ||
      sameHistoryIdentity(row.nonce, echo.browser_nonce) ||
      sameHistoryIdentity(row.expectedNative, echo.uuid) ||
      sameHistoryIdentity(row.nativeSubmission, echo.uuid) ||
      (driver === "codex" &&
        sameHistoryIdentity(row.correlation, echo.correlation_id)) ||
      (driver === "claude" &&
        !echo.native_uuid_ambiguous &&
        !row.nativeSubmission &&
        !row.expectedNative &&
        sameHistoryIdentity(row.nonce, echo.uuid)))
  );
}

export function matchesUserEcho(
  row: HistoryUserIdentity,
  echo: ItemStartedEvent,
  driver: string,
): boolean {
  return (
    sameUserScope(row, {
      parent: echo.parent_tool_use_id,
      sidechain: echo.is_sidechain,
    }) && matchesEchoIdentity(row, echo, driver)
  );
}

export function isRootSubmissionClaim(
  row: HistoryUserIdentity,
  echo: ItemStartedEvent,
  driver: string | undefined,
): boolean {
  return (
    !!echo.is_sidechain &&
    isRootHistoryUser(row) &&
    matchesEchoIdentity(row, echo, driver)
  );
}

// A window can rebuild a nested row at a newer origin. The reducer validates
// identity for context bases and scope for ordinary echo bases. The
// full-stream index, recorder and checker determine the correct origin.
export function matchesHistoryContextTarget(
  row: {
    nativeId?: string;
    originSeq?: number;
    noticeOrigins?: ReadonlyMap<string, number | undefined>;
  },
  id: string,
  origin: number | null,
): boolean {
  return (
    (sameHistoryIdentity(row.nativeId, id) && row.originSeq === origin) ||
    row.noticeOrigins?.get(id) === origin
  );
}

export function followsHistoryContext(
  candidate: { position: number; insertion: number },
  previous: { position: number; insertion: number },
): boolean {
  return (
    candidate.position > previous.position ||
    (candidate.position === previous.position &&
      candidate.insertion >= previous.insertion)
  );
}

export function historyRunKey(taskId: string, runId?: string): string {
  return JSON.stringify([taskId, runId ?? ""]);
}

export function isHistoryItemTarget(
  itemType: string,
  kind: "block" | "tool",
): boolean {
  return kind === "tool"
    ? itemType === "tool_use"
    : itemType !== "user_message";
}

export function sameHistoryRun(
  taskId: string,
  runId: string | undefined,
  event: { task_id: string; run_id?: string },
): boolean {
  return taskId === event.task_id && (runId ?? "") === (event.run_id ?? "");
}
