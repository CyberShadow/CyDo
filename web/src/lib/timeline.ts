import type { Block, DisplayMessage } from "../types";

export type TimelineChildren = ReadonlyMap<string, readonly DisplayMessage[]>;

export const timelineGroupingCalls = { count: 0 };

export function groupNestedChildren(
  messages: readonly DisplayMessage[],
  previous: TimelineChildren,
): TimelineChildren {
  if ((import.meta.env as ImportMetaEnv | undefined)?.MODE === "test")
    timelineGroupingCalls.count++;
  const groups = new Map<string, DisplayMessage[]>();
  for (const message of messages) {
    if (!message.parentToolUseId) continue;
    const children = groups.get(message.parentToolUseId);
    if (children) children.push(message);
    else groups.set(message.parentToolUseId, [message]);
  }
  const childrenByParent = new Map<string, readonly DisplayMessage[]>();
  for (const [id, children] of groups) {
    const old = previous.get(id);
    childrenByParent.set(
      id,
      old?.length === children.length &&
        !old.some((child, index) => child !== children[index])
        ? old
        : children,
    );
  }
  return childrenByParent;
}

export const noChildren: TimelineChildren = Object.freeze(new Map());

export function ownsToolChildren(block: Block): boolean {
  return block.type === "tool_use" && !!block.name && block.completed;
}

export function selectToolChildren(
  blocks: readonly Block[],
  byParent: TimelineChildren,
  cached: TimelineChildren,
): TimelineChildren {
  let selected: Map<string, readonly DisplayMessage[]> | undefined;
  for (const block of blocks) {
    if (!ownsToolChildren(block)) continue;
    const children = byParent.get(block.itemId);
    if (!children?.length) continue;
    selected ??= new Map();
    selected.set(block.itemId, children);
  }

  if (!selected) return noChildren;
  if (selected.size !== cached.size) return selected;
  for (const [id, children] of selected) {
    if (cached.get(id) !== children) return selected;
  }
  return cached;
}
