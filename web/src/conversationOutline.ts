import { partitionTimeline } from "./lib/timeline";
import type { Block, TaskState } from "./types";
import {
  canonicalUserTextFromContentAndMeta,
  canonicalUserTextFromDisplayMessage,
} from "./userText";

export interface ConversationOutlineEntry {
  kind: "user" | "agent";
  badge?: { label: string; class: "meta meta-kind" | "synthetic" };
  preview: string;
  key: string;
  messageKey: string;
  final: boolean;
}

export function outlinePreview(text: string): string {
  let preview = "";
  let points = 0;
  let space = false;
  for (const point of text) {
    if (points === 80) break;
    if (/\s/u.test(point)) {
      space = points > 0;
      continue;
    }
    if (space) {
      preview += " ";
      space = false;
      if (++points === 80) break;
    }
    preview += point;
    ++points;
  }
  return preview;
}

const blockPreviews = new WeakMap<Block, string>();

export function conversationOutline({
  messages,
  blocks,
}: Pick<TaskState, "messages" | "blocks">): ConversationOutlineEntry[] {
  const { topLevelMessages } = partitionTimeline(messages);
  const entries: ConversationOutlineEntry[] = [];
  for (const msg of topLevelMessages) {
    // Turn metadata can mark the entire assistant row after its blocks start.
    if (msg.isSidechain) continue;
    if (msg.type === "user") {
      const seq = Array.isArray(msg.seq) ? msg.seq[0] : msg.seq;
      if (
        seq === undefined ||
        msg.pending ||
        msg.isMeta ||
        msg.isCompactSummary
      )
        continue;

      const text = msg.cydoMeta
        ? canonicalUserTextFromContentAndMeta(undefined, msg.cydoMeta) ||
          msg.cydoMeta.label
        : canonicalUserTextFromDisplayMessage(msg);
      entries.push({
        kind: "user",
        badge: msg.cydoMeta
          ? { label: msg.cydoMeta.label, class: "meta meta-kind" }
          : msg.isSynthetic
            ? { label: "synthetic", class: "synthetic" }
            : undefined,
        preview: outlinePreview(text),
        key: msg.id,
        messageKey: msg.id,
        final: false,
      });
    } else if (msg.type === "assistant") {
      for (const key of msg.blockIds ?? []) {
        const block = blocks.get(key);
        if (block?.type !== "text" || block.isSidechain) continue;
        let preview = blockPreviews.get(block);
        if (preview === undefined) {
          preview = outlinePreview(block.text);
          blockPreviews.set(block, preview);
        }
        if (!preview) continue;
        entries.push({
          kind: "agent",
          preview,
          key,
          messageKey: msg.id,
          final: false,
        });
      }
    }
  }
  for (const [index, entry] of entries.entries()) {
    entry.final =
      entry.kind === "agent" && entries[index + 1]?.kind !== "agent";
  }
  return entries;
}
