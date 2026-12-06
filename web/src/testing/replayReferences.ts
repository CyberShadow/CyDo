import type { HistoryReferences } from "../frameDispatch";
import {
  isRootHistoryUser,
  isRootSubmissionClaim,
  isUserEcho,
  matchesHistoryConsumption,
  matchesHistoryReceipt,
  matchesUserEcho,
  sameHistoryIdentity,
} from "../historyReferenceTargets";
import type { AgnosticEvent } from "../protocol";

import { replayItemReferences } from "./replayItemReferences";
import { createWireReferenceChecker } from "./wireReferenceChecker";

interface UserRow {
  id: number;
  kind: "receipt" | "start" | "echo";
  seq: number;
  position: number;
  uuid?: string;
  nativeSubmission?: string;
  wireNativeSubmission?: string;
  nonce?: string;
  correlation?: string;
  expectedNative?: string;
  parent?: string;
  sidechain: boolean;
  pending: boolean;
  provisional: boolean;
  echoPending: boolean;
}

interface Receipt {
  event: AgnosticEvent;
  agentAcked?: boolean;
  browserNonce?: string;
  nativeUuid?: string;
  correlationId?: string;
}

type CaptureFrame = (
  seq: number,
  envelope: object,
  references?: HistoryReferences,
) => void;

let createCapture: ((driver: string) => CaptureFrame) | undefined;

export function enableReferenceCapture(factory: typeof createCapture) {
  createCapture = factory;
}

function hasMergeIdentity(row: UserRow, id: string) {
  return (
    isRootHistoryUser(row) &&
    [row.uuid, row.wireNativeSubmission, row.nonce].some((value) =>
      sameHistoryIdentity(value, id),
    )
  );
}

// Reference-parity checks that this recorder agrees with ReferenceIndex
// on every stream the suite stamps.
// Test streams use a scan in display order. Keep the identity fields and
// eligibility predicates separate, as in ReferenceIndex.
export function replayReferenceRecorder(configuredDriver = "") {
  const users = new Map<number, UserRow>();
  const items = replayItemReferences((id) => {
    let last: UserRow | undefined;
    for (const row of users.values()) {
      if (
        row.uuid === id &&
        (!last ||
          row.position > last.position ||
          (row.position === last.position && row.seq > last.seq))
      )
        last = row;
    }
    return last;
  });
  const mergedUsers = new Map<string, { entity: number; mergeSeq: number }>();
  let driver = configuredDriver;

  function firstUser(matches: (row: UserRow) => boolean): UserRow | undefined {
    let first: UserRow | undefined;
    for (const row of users.values()) {
      if (
        matches(row) &&
        (!first ||
          row.position < first.position ||
          (row.position === first.position && row.seq < first.seq))
      )
        first = row;
    }
    return first;
  }

  const recorder = {
    recordReceipt(
      seq: number,
      { browserNonce, nativeUuid, correlationId }: Receipt,
    ): number | null | undefined {
      if (!browserNonce && !nativeUuid) return undefined;
      const previous = firstUser((row) =>
        matchesHistoryReceipt(row, {
          nonce: browserNonce,
          nativeUuid,
          correlation: correlationId,
        }),
      );
      if (previous) return previous.seq;
      users.set(seq, {
        id: seq,
        kind: "receipt",
        seq,
        position: seq,
        nonce: browserNonce,
        correlation: correlationId,
        nativeSubmission: nativeUuid,
        wireNativeSubmission: nativeUuid,

        sidechain: false,
        pending: true,
        provisional: true,
        echoPending: false,
      });
      return null;
    },
    emit(event: AgnosticEvent, seq: number): HistoryReferences | undefined {
      switch (event.type) {
        case "session/init":
          if (event.agent) driver = event.agent;
          return;
        case "item/started": {
          const parent = event.parent_tool_use_id || "";
          if (event.item_type !== "user_message") {
            if (
              !parent &&
              !event.is_sidechain &&
              ["text", "thinking", "tool_use"].includes(event.item_type)
            ) {
              for (const row of users.values()) {
                if (row.echoPending) row.echoPending = row.pending = false;
              }
            }
            return items.emit(event, seq);
          }
          const dependent = isUserEcho(event);
          if (
            dependent &&
            isRootHistoryUser({ parent, sidechain: event.is_sidechain })
          ) {
            let latest: { entity: number; mergeSeq: number } | undefined;
            for (const identity of [
              event.uuid,
              event.native_submission_uuid,
              event.browser_nonce,
            ]) {
              if (!identity) continue;
              const candidate = mergedUsers.get(identity);
              if (
                candidate &&
                (!latest || candidate.mergeSeq > latest.mergeSeq)
              )
                latest = candidate;
            }
            if (latest)
              return {
                base: users.get(latest.entity)?.seq ?? null,
                mergeBase: latest.mergeSeq,
              };
          }
          if (
            dependent &&
            event.is_sidechain &&
            firstUser((row) => isRootSubmissionClaim(row, event, driver))
          )
            throw new Error("Sidechain echo claims a root submission");

          const previous = dependent
            ? firstUser((row) => matchesUserEcho(row, event, driver))
            : undefined;
          const id = previous?.id ?? seq;
          const base = previous?.seq ?? null;
          const echoPending =
            previous?.pending === true && event.is_replay === true;
          const row: UserRow = {
            id,
            kind: dependent ? "echo" : "start",
            seq,
            position: event.is_meta ? seq : (items.activeRow(parent) ?? seq),
            uuid: event.uuid,
            nonce: event.browser_nonce,
            correlation: event.correlation_id,
            nativeSubmission: event.native_submission_uuid,
            wireNativeSubmission: event.native_submission_uuid,
            parent: event.parent_tool_use_id,
            sidechain: event.is_sidechain === true,
            pending: event.pending === true || echoPending,
            provisional: false,
            echoPending,
          };
          users.set(id, row);
          return dependent ? { base } : undefined;
        }
        case "user_message/consumed": {
          const row = firstUser((row) => matchesHistoryConsumption(row, event));
          if (!row) return { base: null };
          if (
            event.consumed_as === "cancelled" ||
            (event.consumed_as === "turn_start" &&
              row.uuid?.startsWith("enqueue-") &&
              event.native_uuid &&
              event.native_uuid !== event.uuid)
          ) {
            users.delete(row.id);
          } else {
            row.pending = row.echoPending = false;
            if (row.provisional) {
              row.expectedNative = event.native_uuid;
              row.provisional = !!event.native_uuid;
            }
            if (event.consumed_as === "steering")
              row.nativeSubmission = event.native_uuid;
          }
          return { base: row.seq };
        }
        case "user_message/merged": {
          const canonical = firstUser(
            (row) =>
              row.kind === "echo" &&
              isRootHistoryUser(row) &&
              row.uuid === event.uuid,
          );
          if (canonical)
            for (const member of event.merged_uuids)
              mergedUsers.set(member, { entity: canonical.id, mergeSeq: seq });
          for (const row of users.values()) {
            if (
              row !== canonical &&
              event.merged_uuids.some((id) => hasMergeIdentity(row, id))
            )
              users.delete(row.id);
          }
          return { base: canonical?.seq ?? null };
        }
        default:
          return items.emit(event, seq);
      }
    },
  };

  const capture = createCapture?.(configuredDriver);
  const checker = createWireReferenceChecker(configuredDriver);

  return {
    emit(event: AgnosticEvent, seq: number) {
      const references = recorder.emit(event, seq);
      checker.check({
        seq,
        event,
        base: references?.base,
        anchor_base: references?.anchorBase,
        launcher_base: references?.launcherBase,
        merge_base: references?.mergeBase ?? undefined,
      });
      capture?.(seq, { event }, references);
      return references;
    },
    recordReceipt(seq: number, receipt: Receipt) {
      const base = recorder.recordReceipt(seq, receipt);
      const envelope = {
        unconfirmedUserEvent: receipt.event,
        browser_nonce: receipt.browserNonce,
        native_uuid: receipt.nativeUuid,
        correlation_id: receipt.correlationId,
        agent_acked: receipt.agentAcked,
      };
      checker.check({ seq, ...envelope, base });
      capture?.(seq, envelope, { base });
      return base;
    },
  };
}
