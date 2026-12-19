import assert from "node:assert/strict";
import {
  historyReferenceTargets,
  historyRunKey,
  followsHistoryContext,
  isHistoryItemTarget,
  isRootSubmissionClaim,
  matchesHistoryConsumption,
  matchesHistoryUserOrigin,
  matchesHistoryReceipt,
  matchesUserEcho,
  sameHistoryIdentity,
  isUserEcho,
  type HistoryReferenceField,
  type HistoryReferenceKind,
} from "../historyReferenceTargets";
import type {
  AgnosticEvent,
  SequencedUserReceipt,
  TaskEventSeqEnvelope,
} from "../protocol";

export type WireReferenceFrame = Omit<
  TaskEventSeqEnvelope,
  "tid" | "ts" | "event"
> &
  Partial<
    Pick<TaskEventSeqEnvelope, "event"> &
      Pick<
        SequencedUserReceipt,
        | "unconfirmedUserEvent"
        | "browser_nonce"
        | "native_uuid"
        | "correlation_id"
      >
  >;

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
  pending?: boolean;
  provisional?: boolean;
  echoPending?: boolean;
  expectedNative?: string;
  uuid?: string;
  nonce?: string;
  nativeSubmission?: string;
  originSubmission?: string;
  correlation?: string;
  parent?: string;
  sidechain?: boolean;
}

export function createWireReferenceChecker(configuredDriver = "") {
  let driver = configuredDriver;
  const prior = new Map<number, WireReferenceFrame>();
  const users = new Map<number, WireUser>();
  const items = new Map<string, { origin: number; row: AssistantRow }>();
  const streams = new Map<string, AssistantRow>();
  const launchers = new Map<number, string>();
  const standalone = new Map<string, number>();
  const context = new Map<number, { id: string; position: number }>();

  return {
    check(frame: WireReferenceFrame): void {
      const { event, seq } = frame;
      const label = `seq ${seq} (${event?.type ?? "receipt"})`;
      const target = historyReferenceTargets(
        frame.unconfirmedUserEvent && (frame.browser_nonce || frame.native_uuid)
          ? "receipt"
          : event,
      );
      const scope =
        event?.type === "item/started" ||
        event?.type === "turn/delta" ||
        event?.type === "turn/stop"
          ? event.parent_tool_use_id || ""
          : "";
      const active = streams.get(scope);
      let expectedRow: number | null | undefined;
      switch (event?.type) {
        case "item/started":
          if (event.item_type !== "user_message") {
            expectedRow = active?.origin ?? seq;
            assert.equal(
              frame.base,
              active?.items.get(event.item_id),
              `${label}: duplicate base`,
            );
          } else if (!event.is_meta) {
            expectedRow = active?.origin;
          }
          break;
        case "turn/delta":
        case "turn/stop":
          expectedRow = active?.origin ?? null;
          break;
        case "turn/result":
        case "agent/notice":
        case "turn/retracted":
        case "agent/unrecognized":
        case "cydo/task_diagnostic":
          expectedRow = streams.get("")?.origin ?? null;
          break;
      }
      assert.equal(frame.row_base, expectedRow, `${label}: row_base`);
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
                  : event?.type === "user_message/origin"
                    ? (row) =>
                        matchesHistoryUserOrigin(
                          row.uuid,
                          row.originSubmission,
                          event,
                        )
                    : (row) =>
                        event?.type === "user_message/consumed" &&
                        matchesHistoryConsumption(row, event),
            )
          : undefined;

      function matches(
        kind: HistoryReferenceKind,
        field: HistoryReferenceField,
        parent: WireReferenceFrame,
      ) {
        const origin = parent.seq;
        const start = parent.event;
        switch (kind) {
          case "patch": {
            assert.equal(event?.type, "cydo/event_patch");
            if (event.isCompactSummary) {
              if (
                !userStart(start) ||
                start.pending ||
                start.is_sidechain ||
                start.parent_tool_use_id
              )
                return false;
              if (!event.boundary) return true;
            }
            switch (event.boundary?.kind) {
              case "agent_turn":
                return (
                  start?.type === "turn/stop" &&
                  !start.is_sidechain &&
                  !start.parent_tool_use_id
                );
              case "provisional_user":
                return (
                  userStart(start) &&
                  !!start.pending &&
                  event.boundary.anchor.startsWith("enqueue-") &&
                  !start.is_meta &&
                  !start.is_synthetic &&
                  !start.is_sidechain &&
                  !start.parent_tool_use_id
                );
              case "user":
              default:
                return (
                  userStart(start) &&
                  !start.pending &&
                  !start.is_meta &&
                  !start.is_synthetic &&
                  !start.is_sidechain &&
                  !start.parent_tool_use_id
                );
            }
          }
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
              (event?.type === "item/started"
                ? active?.items.get(start.item_id) === origin
                : items.get(start.item_id)?.origin === origin) &&
              (event?.type !== "item/abandoned" || !start.parent_tool_use_id)
            );
          }
          case "launcher":
            return origin === launcher;
          case "standalone":
            return origin === standaloneOrigin;
          case "run":
            return origin === runOwner;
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

      for (const field of ["base", "anchor_base", "launcher_base"] as const) {
        const reference = target[field];
        const value = frame[field];
        if (reference?.optional && value === undefined) continue;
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
      let expectedEchoPending: true | undefined;
      const confirmed: number[] = [];
      if (frame.unconfirmedUserEvent && base === null)
        users.set(seq, {
          position: seq,
          pending: true,
          provisional: true,
          nonce: frame.browser_nonce,
          nativeSubmission: frame.native_uuid,
          originSubmission: frame.native_uuid,
          correlation: frame.correlation_id,
        });
      switch (event?.type) {
        case "session/init":
          if (event.agent) driver = event.agent;
          break;
        case "item/started": {
          if (event.item_type === "user_message") {
            const echoPending =
              typeof base === "number" &&
              !!event.is_replay &&
              !!users.get(base)?.pending;
            if (echoPending) expectedEchoPending = true;
            const inheritedSubmission =
              typeof base === "number"
                ? users.get(base)!.originSubmission
                : undefined;
            if (typeof base === "number") users.delete(base);
            users.set(seq, {
              position: event.is_meta
                ? seq
                : (streams.get(event.parent_tool_use_id || "")?.origin ?? seq),
              pending: !!event.pending || echoPending,
              echoPending,
              uuid: event.uuid,
              nonce: event.browser_nonce,
              nativeSubmission: event.native_submission_uuid,
              originSubmission:
                event.native_submission_uuid ?? inheritedSubmission,
              correlation: event.correlation_id,
              parent: event.parent_tool_use_id,
              sidechain: event.is_sidechain,
            });
            break;
          }
          const scope = event.parent_tool_use_id || "";
          if (
            !scope &&
            !event.is_sidechain &&
            ["text", "thinking", "tool_use"].includes(event.item_type)
          ) {
            for (const [origin, row] of users) {
              if (!row.echoPending) continue;
              confirmed.push(origin);
              row.echoPending = row.pending = false;
            }
          }
          const row = streams.get(scope) ?? {
            origin: seq,
            scope,
            items: new Map<string, number>(),
            embedded: false,
          };
          if (event.uuid)
            context.set(row.origin, { id: event.uuid, position: row.origin });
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
                row.nativeSubmission = row.originSubmission = event.native_uuid;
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
      assert.equal(
        frame.echo_pending,
        expectedEchoPending,
        `${label}: echo_pending`,
      );
      assert.deepEqual(
        frame.confirmed_bases,
        confirmed.length ? confirmed.sort((a, b) => a - b) : undefined,
        `${label}: confirmed_bases`,
      );
    },
  };
}
