import type { HistoryReferences } from "../frameDispatch";
import { isUserEcho } from "../historyReferenceTargets";
import type { AgnosticEvent } from "../protocol";

import { replayItemReferences } from "./replayItemReferences";
import { createWireReferenceChecker } from "./wireReferenceChecker";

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

// Reference-parity checks that this recorder agrees with ReferenceIndex
// on every stream the suite stamps.
export function replayReferenceRecorder(configuredDriver = "") {
  const items = replayItemReferences();
  const users = new Map<string, number>();

  function recordUser(seq: number, identities: (string | undefined)[]) {
    for (const id of identities) if (id) users.set(id, seq);
  }

  const recorder = {
    recordReceipt(
      seq: number,
      { browserNonce, nativeUuid, correlationId }: Receipt,
    ): number | null | undefined {
      if (!browserNonce && !nativeUuid) return undefined;
      const ids = [browserNonce, nativeUuid, correlationId];
      const prior = ids
        .map((id) => users.get(id ?? ""))
        .find((origin) => origin !== undefined);
      if (prior !== undefined) return prior;
      recordUser(seq, ids);
      return null;
    },
    emit(event: AgnosticEvent, seq: number): HistoryReferences | undefined {
      switch (event.type) {
        case "item/started": {
          if (event.item_type !== "user_message") {
            return items.emit(event, seq);
          }
          const ids = [
            event.uuid,
            event.native_submission_uuid,
            event.browser_nonce,
            event.correlation_id,
          ];
          const base =
            ids
              .map((id) => users.get(id ?? ""))
              .find((origin) => origin !== undefined) ?? null;
          recordUser(seq, ids);
          if (isUserEcho(event)) return { base };
          return;
        }
        case "user_message/consumed": {
          const base =
            users.get(event.uuid) ??
            users.get(event.correlation_id ?? "") ??
            null;
          if (
            event.consumed_as === "cancelled" ||
            (event.consumed_as === "turn_start" &&
              event.uuid.startsWith("enqueue-") &&
              event.native_uuid &&
              event.native_uuid !== event.uuid)
          ) {
            users.delete(event.uuid);
            if (event.correlation_id) users.delete(event.correlation_id);
          }
          return { base };
        }
        case "user_message/merged":
          return { base: users.get(event.uuid)! };
        default:
          return items.emit(event, seq);
      }
    },
  };

  const capture = createCapture?.(configuredDriver);
  const checker = createWireReferenceChecker();

  return {
    emit(event: AgnosticEvent, seq: number) {
      const references = recorder.emit(event, seq);
      if (
        !(
          event.type === "item/started" && event.item_type === "user_message"
        ) &&
        event.type !== "user_message/consumed" &&
        event.type !== "user_message/merged"
      )
        checker.check({
          seq,
          event,
          base: references?.base,
          anchor_base: references?.anchorBase,
          launcher_base: references?.launcherBase,
        });
      capture?.(seq, { event }, references);
      return references;
    },
    recordReceipt(seq: number, receipt: Receipt) {
      const base = recorder.recordReceipt(seq, receipt);
      capture?.(
        seq,
        {
          unconfirmedUserEvent: receipt.event,
          browser_nonce: receipt.browserNonce,
          native_uuid: receipt.nativeUuid,
          correlation_id: receipt.correlationId,
          agent_acked: receipt.agentAcked,
        },
        { base },
      );
      return base;
    },
  };
}
