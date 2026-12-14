import { stripSuggestionTags } from "./lib/suggestionTags";
import { messageBadges } from "./components/MessageBadges";
import { readAskUserQuestion } from "./askUserQuestion";
import type { Block, DisplayMessage, TaskState } from "./types";
import {
  canonicalUserTextFromContentAndMeta,
  canonicalUserTextFromDisplayMessage,
} from "./userText";

export interface ConversationOutlineEntry {
  kind: "user" | "agent";
  badge?: ReturnType<typeof messageBadges>[number];
  cydoLabel?: string;
  cydoLabelIsPreview?: boolean;
  questionCount?: number;
  preview: string;
  key: string;
  messageKey: string;
  blockKey?: string;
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

// Keep the raw history outline contract in sync with outline-text-vectors.json
// and the full-replay capture in outlineStreams.test.ts.
export function outlineTextPrefix(text: string): string {
  let prefix = "";
  let points = 0;
  for (const point of text) {
    if (points === 512) break;
    prefix += point;
    points++;
  }
  return prefix;
}

export function isOutlineWhitespaceOnly(text: string): boolean {
  return !/\S/u.test(text);
}

export function outlineUserBody(msg: DisplayMessage): string {
  return msg.cydoMeta
    ? canonicalUserTextFromContentAndMeta(undefined, msg.cydoMeta)
    : canonicalUserTextFromDisplayMessage(msg);
}

function outlineAnswerParts({
  answers,
  comment,
}: NonNullable<ReturnType<typeof readAskUserQuestion>>): string[] {
  return [
    ...answers.flatMap((value) =>
      !value
        ? []
        : value.joined != null
          ? [value.joined]
          : [...(value.selectedOptions ?? []), value.customText ?? ""],
    ),
    comment ?? "",
  ];
}

export function outlineAnswerText(
  ask: NonNullable<ReturnType<typeof readAskUserQuestion>>,
): string {
  return outlineAnswerParts(ask)
    .filter((part) => !isOutlineWhitespaceOnly(part))
    .join(" · ");
}

const blockPreviews = new WeakMap<Block, string>();

export function conversationOutline({
  messages,
  blocks,
}: Pick<TaskState, "messages" | "blocks">): ConversationOutlineEntry[] {
  const entries: ConversationOutlineEntry[] = [];
  for (const msg of messages) {
    // Turn metadata can mark the entire assistant row after its blocks start.
    if (msg.parentToolUseId || msg.isSidechain) continue;
    if (msg.type === "user") {
      const seq = Array.isArray(msg.seq) ? msg.seq[0] : msg.seq;
      if (
        seq === undefined ||
        msg.pending ||
        msg.isMeta ||
        msg.isCompactSummary
      )
        continue;

      const cydoLabel = msg.cydoMeta?.label;
      const body = outlinePreview(outlineUserBody(msg));
      entries.push({
        kind: "user",
        badge: messageBadges(msg).find(
          ({ class: name }) => name === "steering" || name === "synthetic",
        ),
        cydoLabel,
        cydoLabelIsPreview: !!cydoLabel && !body,
        preview: body || outlinePreview(cydoLabel ?? ""),
        key: msg.id,
        messageKey: msg.id,
        final: false,
      });
    } else if (msg.type === "assistant") {
      for (const key of msg.blockIds ?? []) {
        const block = blocks.get(key);
        if (!block || block.isSidechain) continue;
        if (block.type === "tool_use") {
          const ask = readAskUserQuestion(block);
          if (!ask) continue;
          const { questions, answers, comment } = ask;
          entries.push({
            kind: "agent",
            questionCount: questions.length,
            preview: outlinePreview(questions[0]!.question),
            key,
            messageKey: msg.id,
            blockKey: key,
            final: false,
          });
          if (!comment && !answers.some((answer) => answer !== null)) continue;
          const preview = outlinePreview(
            outlineAnswerParts(ask)
              .map(outlinePreview)
              .filter(Boolean)
              .join(" · "),
          );
          entries.push({
            kind: "user",
            preview,
            key: `${key}:answer`,
            messageKey: msg.id,
            blockKey: key,
            final: false,
          });
          continue;
        }
        if (block.type !== "text") continue;
        let preview = blockPreviews.get(block);
        if (preview === undefined) {
          preview = outlinePreview(stripSuggestionTags(block.text));
          blockPreviews.set(block, preview);
        }
        if (!preview) continue;
        entries.push({
          kind: "agent",
          preview,
          key,
          messageKey: msg.id,
          blockKey: key,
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
