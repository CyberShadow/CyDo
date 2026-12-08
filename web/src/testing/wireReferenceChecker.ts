import assert from "node:assert/strict";
import {
  historyReferenceTargets,
  historyRunKey,
  followsHistoryContext,
  isRootHistoryUser,
  isHistoryItemTarget,
  isRootSubmissionClaim,
  matchesHistoryConsumption,
  matchesHistoryReceipt,
  matchesUserEcho,
  sameHistoryIdentity,
  isUserEcho,
  type HistoryReferenceField,
  type HistoryReferenceKind,
} from "../historyReferenceTargets";
import type { AgnosticEvent } from "../protocol";

export interface WireReferenceFrame {
  seq: number;
  event?: AgnosticEvent;
  unconfirmedUserEvent?: AgnosticEvent;
  browser_nonce?: string;
  native_uuid?: string;
  correlation_id?: string;
  base?: number | null;
  anchor_base?: number | null;
  launcher_base?: number | null;
  merge_base?: number;
}

type Start = Extract<AgnosticEvent, { type: "item/started" }>;

function userStart(event: AgnosticEvent | undefined): event is Start {
  return event?.type === "item/started" && event.item_type === "user_message";
}

interface AssistantRow {
  origin: number;
  scope: string;
  items: Map<string, number>;
  embedded: boolean;
}

interface WireUser {
  position: number;
  echo?: boolean;
  pending?: boolean;
  provisional?: boolean;
  echoPending?: boolean;
  expectedNative?: string;
  uuid?: string;
  nonce?: string;
  nativeSubmission?: string;
  wireNativeSubmission?: string;
  correlation?: string;
  parent?: string;
  sidechain?: boolean;
}

export function createWireReferenceChecker(configuredDriver = "") {
  let driver = configuredDriver;
  const prior = new Map<number, WireReferenceFrame>();
  const users = new Map<number, WireUser>();
  const mergedMembers = new Map<string, number>();
  const canonicalOrigins = new Map<number, number>();
  const items = new Map<string, { origin: number; row: AssistantRow }>();
  const streams = new Map<string, AssistantRow>();
  const launchers = new Map<number, string>();
  const standalone = new Map<string, number>();
  const context = new Map<number, { id: string; position: number }>();

  function rootEcho(frame: WireReferenceFrame): boolean {
    const event = frame.event;
    return (
      userStart(event) &&
      isUserEcho(event) &&
      frame.merge_base === undefined &&
      isRootHistoryUser({
        parent: event.parent_tool_use_id,
        sidechain: event.is_sidechain,
      })
    );
  }

  return {
    check(frame: WireReferenceFrame): void {
      const { event, seq } = frame;
      const label = `seq ${seq} (${event?.type ?? "receipt"})`;
      const target = historyReferenceTargets(
        frame.unconfirmedUserEvent && (frame.browser_nonce || frame.native_uuid)
          ? "receipt"
          : event,
        frame.merge_base !== undefined,
      );
      const memberIds =
        userStart(event) &&
        isUserEcho(event) &&
        isRootHistoryUser({
          parent: event.parent_tool_use_id,
          sidechain: event.is_sidechain,
        })
          ? [event.uuid, event.native_submission_uuid, event.browser_nonce]
          : [];
      let latestMerge: number | undefined;
      for (const id of memberIds) {
        if (!id) continue;
        const merge = mergedMembers.get(id);
        if (
          merge !== undefined &&
          (latestMerge === undefined || merge > latestMerge)
        )
          latestMerge = merge;
      }
      assert.equal(frame.merge_base, latestMerge, `${label}: merge_base`);

      const run =
        event?.type === "task/started" ||
        event?.type === "task/notification" ||
        event?.type === "task/updated"
          ? historyRunKey(event.task_id, event.run_id)
          : undefined;
      const launcher =
        run === undefined
          ? undefined
          : [...launchers].reduce<number | undefined>(
              (first, [origin, key]) =>
                key === run && (first === undefined || origin < first)
                  ? origin
                  : first,
              undefined,
            );
      const standaloneOrigin =
        run === undefined ? undefined : standalone.get(run);
      const runOwner = launcher ?? standaloneOrigin;

      const receipt = {
        nonce: frame.browser_nonce,
        nativeUuid: frame.native_uuid,
        correlation: frame.correlation_id,
      };
      function firstUser(
        check: (row: WireUser) => boolean,
      ): number | undefined {
        let first: number | undefined;
        for (const [seq, row] of users) {
          if (!check(row)) continue;
          if (
            first === undefined ||
            row.position < users.get(first)!.position ||
            (row.position === users.get(first)!.position && seq < first)
          )
            first = seq;
        }
        return first;
      }

      function contextOrigin(id: string | undefined): number | undefined {
        if (!id) return undefined;
        let origin: number | undefined;
        let order = { position: -1, insertion: -1 };
        for (const [seq, row] of users) {
          const candidate = { position: row.position, insertion: seq };
          if (
            sameHistoryIdentity(row.uuid, id) &&
            followsHistoryContext(candidate, order)
          ) {
            origin = seq;
            order = candidate;
          }
        }
        for (const [seq, row] of context) {
          const candidate = { position: row.position, insertion: Infinity };
          if (
            sameHistoryIdentity(row.id, id) &&
            followsHistoryContext(candidate, order)
          ) {
            origin = seq;
            order = candidate;
          }
        }
        return origin;
      }

      if (userStart(event) && isUserEcho(event) && event.is_sidechain)
        assert.equal(
          firstUser((row) => isRootSubmissionClaim(row, event, driver)),
          undefined,
          `${label}: Sidechain echo claims a root submission`,
        );

      const userOrigin =
        target.base?.kind === "user"
          ? firstUser(
              frame.unconfirmedUserEvent
                ? (row) => matchesHistoryReceipt(row, receipt)
                : userStart(event)
                  ? (row) => matchesUserEcho(row, event, driver)
                  : (row) =>
                      event?.type === "user_message/consumed" &&
                      matchesHistoryConsumption(row, event),
            )
          : undefined;

      function matches(
        kind: HistoryReferenceKind,
        field: HistoryReferenceField,
        parent: WireReferenceFrame,
      ): boolean {
        const origin = parent.seq;
        const start = parent.event;
        switch (kind) {
          case "block":
          case "tool": {
            const id =
              event?.type === "task/started"
                ? event.tool_use_id
                : event?.type === "agent/context"
                  ? event.owner.id
                  : event && "item_id" in event
                    ? event.item_id
                    : undefined;
            return (
              start?.type === "item/started" &&
              isHistoryItemTarget(start.item_type, kind) &&
              start.item_id === id &&
              items.get(start.item_id)?.origin === origin &&
              (event?.type !== "item/abandoned" || !start.parent_tool_use_id)
            );
          }
          case "launcher":
            return origin === launcher;
          case "standalone":
            return origin === standaloneOrigin;
          case "run":
            return origin === runOwner;
          case "merge":
            return (
              start?.type === "user_message/merged" &&
              memberIds.some(
                (id) => id !== undefined && start.merged_uuids.includes(id),
              )
            );
          case "canonical":
            return (
              rootEcho(parent) &&
              users.has(origin) &&
              (latestMerge === undefined ||
                canonicalOrigins.get(latestMerge) === origin) &&
              (event?.type !== "user_message/merged" ||
                firstUser(
                  (row) =>
                    sameHistoryIdentity(row.uuid, event.uuid) &&
                    isRootHistoryUser(row) &&
                    row.echo === true,
                ) === origin)
            );
          case "user":
            return userOrigin === origin;
          case "context": {
            assert.equal(event?.type, "agent/context");
            const id =
              field === "anchor_base" ? event.setup_anchor : event.owner.id;
            return contextOrigin(id) === origin;
          }
        }
      }

      for (const field of [
        "base",
        "anchor_base",
        "launcher_base",
        "merge_base",
      ] as const) {
        const reference = target[field];
        const value = frame[field];
        if (!reference) {
          assert.equal(value, undefined, `${label}: unexpected ${field}`);
        } else if (value === null) {
          assert.ok(reference.nullable, `${label}: null ${field}`);
          switch (reference.kind) {
            case "run":
              assert.equal(
                runOwner,
                undefined,
                `${label}: known run has null base`,
              );
              break;
            case "launcher":
              assert.equal(
                launcher,
                undefined,
                `${label}: known launcher has null base`,
              );
              break;
            case "standalone":
              assert.equal(
                standaloneOrigin,
                undefined,
                `${label}: known standalone run has null base`,
              );
              break;
            case "block":
              if (event?.type === "item/permission")
                assert.ok(
                  !items.has(event.item_id),
                  `${label}: known block has null base`,
                );
              break;
            case "tool":
              if (event?.type === "task/started") {
                const launcher = items.get(event.tool_use_id ?? "");
                const start = launcher && prior.get(launcher.origin)?.event;
                assert.ok(
                  !(
                    start?.type === "item/started" &&
                    start.item_type === "tool_use"
                  ),
                  `${label}: known launch tool has null base`,
                );
              }
              break;
            case "user":
              assert.equal(
                userOrigin,
                undefined,
                `${label}: known user row has null base`,
              );
              break;
          }
        } else {
          assert.ok(
            typeof value === "number" &&
              Number.isSafeInteger(value) &&
              value >= 0 &&
              value < seq,
            `${label}: invalid ${field} ${value}`,
          );
          const parent = prior.get(value);
          assert.ok(
            parent && matches(reference.kind, field, parent),
            `${label}: invalid ${reference.kind} target for ${field} ${value}`,
          );
        }
      }
      prior.set(seq, frame);
      const base = frame.base;
      if (frame.unconfirmedUserEvent && base === null)
        users.set(seq, {
          position: seq,
          pending: true,
          provisional: true,
          nonce: frame.browser_nonce,
          nativeSubmission: frame.native_uuid,
          wireNativeSubmission: frame.native_uuid,
          correlation: frame.correlation_id,
        });
      switch (event?.type) {
        case "session/init":
          if (event.agent) driver = event.agent;
          break;
        case "item/started": {
          if (event.item_type === "user_message") {
            if (frame.merge_base === undefined) {
              const echoPending =
                typeof base === "number" &&
                !!event.is_replay &&
                !!users.get(base)?.pending;
              if (typeof base === "number") {
                users.delete(base);
                for (const [merge, origin] of canonicalOrigins)
                  if (origin === base) canonicalOrigins.set(merge, seq);
              }
              users.set(seq, {
                position: event.is_meta
                  ? seq
                  : (streams.get(event.parent_tool_use_id || "")?.origin ??
                    seq),
                echo: isUserEcho(event),
                pending: !!event.pending || echoPending,
                echoPending,
                uuid: event.uuid,
                nonce: event.browser_nonce,
                nativeSubmission: event.native_submission_uuid,
                wireNativeSubmission: event.native_submission_uuid,
                correlation: event.correlation_id,
                parent: event.parent_tool_use_id,
                sidechain: event.is_sidechain,
              });
            }
            break;
          }
          const scope = event.parent_tool_use_id || "";
          if (
            !scope &&
            !event.is_sidechain &&
            ["text", "thinking", "tool_use"].includes(event.item_type)
          ) {
            for (const row of users.values()) {
              if (row.echoPending) row.echoPending = row.pending = false;
            }
          }
          const row = streams.get(scope) ?? {
            origin: seq,
            scope,
            items: new Map<string, number>(),
            embedded: false,
          };
          const origin = row.items.get(event.item_id) ?? seq;
          row.items.set(event.item_id, origin);
          items.set(event.item_id, { origin, row });
          streams.set(scope, row);
          break;
        }
        case "item/abandoned": {
          const { origin, row } = items.get(event.item_id)!;
          launchers.delete(origin);
          items.delete(event.item_id);
          row.items.delete(event.item_id);
          if (!row.items.size && !row.embedded) {
            if (streams.get(row.scope) === row) streams.delete(row.scope);
            context.delete(row.origin);
          }
          break;
        }
        case "task/started":
          if (typeof base === "number") launchers.set(base, run!);
          else if (!standalone.has(run!)) standalone.set(run!, seq);
          break;
        case "user_message/merged":
          for (const member of event.merged_uuids)
            if (member) mergedMembers.set(member, seq);
          canonicalOrigins.set(seq, base!);
          for (const [origin, row] of users) {
            if (
              origin !== base &&
              isRootHistoryUser(row) &&
              [row.uuid, row.wireNativeSubmission, row.nonce].some(
                (id) => !!id && event.merged_uuids.includes(id),
              )
            )
              users.delete(origin);
          }
          break;
        case "user_message/consumed":
          if (typeof base === "number") {
            const row = users.get(base)!;
            if (
              event.consumed_as === "cancelled" ||
              (event.consumed_as === "turn_start" &&
                row.uuid?.startsWith("enqueue-") &&
                event.native_uuid &&
                event.uuid !== event.native_uuid)
            )
              users.delete(base);
            else {
              row.pending = row.echoPending = false;
              if (row.provisional) {
                row.expectedNative = event.native_uuid;
                row.provisional = !!event.native_uuid;
              }
              if (event.consumed_as === "steering")
                row.nativeSubmission = event.native_uuid;
            }
          }
          break;
        case "turn/stop": {
          const scope = event.parent_tool_use_id || "";
          const row = streams.get(scope);
          if (row && event.uuid)
            context.set(row.origin, { id: event.uuid, position: row.origin });
          streams.delete(scope);
          break;
        }
        case "turn/result":
          streams.delete("");
          break;
        case "agent/command_output":
        case "session/compacted":
          if (event.uuid) context.set(seq, { id: event.uuid, position: seq });
          break;
        case "agent/notice":
        case "turn/retracted":
        case "agent/unrecognized":
        case "cydo/task_diagnostic": {
          const row = streams.get("");
          if (row) row.embedded = true;
          const notice =
            event.type === "turn/retracted"
              ? (event as Partial<typeof event>).notice
              : event;
          if (notice?.type === "agent/notice" && notice.uuid)
            context.set(seq, { id: notice.uuid, position: row?.origin ?? seq });
          break;
        }
      }
    },
  };
}
