import type { HistoryReferences } from "../frameDispatch";
import {
  followsHistoryContext,
  isHistoryItemTarget,
  historyRunKey,
} from "../historyReferenceTargets";
import type { AgnosticEvent } from "../protocol";

interface AssistantRow {
  seq: number;
  scope: string;
  blocks: Map<string, Item>;
  embedded: boolean;
}

interface Item {
  seq: number;
  tool: boolean;
  row: AssistantRow;
  run?: string;
}

interface ContextOrigin {
  seq: number;
  position: number;
}

export function replayItemReferences(
  userContext?: (id: string) => ContextOrigin | undefined,
) {
  const active = new Map<string, AssistantRow>();
  const items = new Map<string, Item>();
  const runs = new Map<
    string,
    { launchers: Set<number>; standalone?: number }
  >();

  const context = new Map<number, { id: string; position: number }>();

  function contextOrigin(id: string): number | null {
    if (!id) return null;
    const user = userContext?.(id);
    let origin = user?.seq ?? null;
    let order = { position: user?.position ?? -1, insertion: user?.seq ?? -1 };
    for (const [seq, entry] of context) {
      const candidate = { position: entry.position, insertion: Infinity };
      if (entry.id === id && followsHistoryContext(candidate, order)) {
        origin = seq;
        order = candidate;
      }
    }
    return origin;
  }

  function unmodelled(pattern: string): never {
    throw new Error(`Unmodelled reference stream: ${pattern}`);
  }

  return {
    activeRow(scope: string) {
      return active.get(scope)?.seq;
    },
    emit(event: AgnosticEvent, seq: number): HistoryReferences | undefined {
      switch (event.type) {
        case "agent/context": {
          const tool = items.get(event.owner.id);
          return {
            base:
              event.owner.kind === "tool"
                ? tool?.tool
                  ? tool.seq
                  : null
                : contextOrigin(event.owner.id),
            ...(event.setup_anchor && {
              anchorBase: contextOrigin(event.setup_anchor),
            }),
          };
        }
        case "turn/delta":
          return {
            rowBase: active.get(event.parent_tool_use_id || "")?.seq ?? null,
          };
        case "turn/stop": {
          const scope = event.parent_tool_use_id || "";
          const row = active.get(scope);
          if (row && event.uuid)
            context.set(row.seq, { id: event.uuid, position: row.seq });
          active.delete(scope);
          return { rowBase: row?.seq ?? null };
        }
        case "agent/command_output":
        case "session/compacted":
          if (event.uuid) context.set(seq, { id: event.uuid, position: seq });
          return;
        case "turn/result": {
          const rowBase = active.get("")?.seq ?? null;
          active.delete("");
          return { rowBase };
        }
        case "agent/notice":
        case "turn/retracted":
        case "agent/unrecognized":
        case "cydo/task_diagnostic": {
          const root = active.get("");
          if (root) root.embedded = true;
          const notice =
            event.type === "turn/retracted"
              ? (event as Partial<typeof event>).notice
              : event;
          if (notice?.type === "agent/notice" && notice.uuid)
            context.set(seq, { id: notice.uuid, position: root?.seq ?? seq });
          return { rowBase: root?.seq ?? null };
        }
        case "item/started": {
          if (event.item_type === "user_message") return;
          const scope = event.parent_tool_use_id || "";
          const row = active.get(scope) ?? {
            seq,
            scope,
            blocks: new Map<string, Item>(),
            embedded: false,
          };
          if (event.uuid)
            context.set(row.seq, { id: event.uuid, position: row.seq });
          const previous = row.blocks.get(event.item_id);
          const item = previous ?? {
            seq,
            tool: isHistoryItemTarget(event.item_type, "tool"),
            row,
          };
          row.blocks.set(event.item_id, item);
          items.set(event.item_id, item);
          active.set(scope, row);
          return { rowBase: row.seq, base: previous?.seq };
        }
        case "item/delta":
        case "item/completed":
        case "item/result":
        case "item/denied":
        case "item/abandoned":
        case "cydo/item_enriched": {
          const item = items.get(event.item_id);
          if (!item)
            return unmodelled(`mutation of unknown item ${event.item_id}`);
          if (event.type === "cydo/item_enriched" && !item.tool)
            unmodelled(`enrichment of non-tool item ${event.item_id}`);
          if (event.type === "item/abandoned") {
            if (item.row.scope)
              unmodelled(`nested abandonment of ${event.item_id}`);
            if (item.run !== undefined)
              runs.get(item.run)!.launchers.delete(item.seq);
            item.row.blocks.delete(event.item_id);
            if (!item.row.blocks.size && !item.row.embedded) {
              if (active.get(item.row.scope) === item.row)
                active.delete(item.row.scope);
              context.delete(item.row.seq);
            }
            items.delete(event.item_id);
          }
          return { base: item.seq };
        }
        case "item/permission":
          return { base: items.get(event.item_id)?.seq ?? null };
        case "task/started":
        case "task/updated":
        case "task/notification": {
          const key = historyRunKey(event.task_id, event.run_id);
          const run = runs.get(key);
          if (event.type === "task/started") {
            const item = items.get(event.tool_use_id ?? "");
            const owner = run ?? {
              launchers: new Set<number>(),
              standalone: undefined,
            };
            if (item?.tool) {
              if (item.run !== undefined)
                runs.get(item.run)!.launchers.delete(item.seq);
              item.run = key;
              owner.launchers.add(item.seq);
            } else {
              owner.standalone ??= seq;
            }
            runs.set(key, owner);
            return { base: item?.tool ? item.seq : null };
          }
          const launcher = run?.launchers.size
            ? Math.min(...run.launchers)
            : null;
          if (event.type === "task/updated")
            return { base: launcher ?? run?.standalone ?? null };
          return {
            base: run?.standalone ?? null,
            launcherBase: launcher,
          };
        }
      }
    },
  };
}
