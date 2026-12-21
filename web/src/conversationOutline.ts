import { plainText, singleLinePreview } from "./lib/plainText";
import type {
  HistoryOutlineEntry,
  HistoryOutlineKind,
} from "./generated/protocol";
import { messageBadges } from "./components/MessageBadges";
import { readAskUserQuestion } from "./askUserQuestion";
import type { Block, DisplayMessage, TaskState } from "./types";
import {
  systemMessageLabel,
  canonicalUserTextFromDisplayMessage,
} from "./userText";
import { selectSystemUserMessageDisplay } from "./systemUserMessageDisplay";

export interface ConversationOutlineEntry {
  kind: "user" | "agent";
  badge?: ReturnType<typeof messageBadges>[number];
  cydoLabel?: string;
  cydoLabelIsPreview?: boolean;
  questionCount?: number;
  preview: string;
  key: string;
  messageKey?: string;
  origin: number;
  originKind: HistoryOutlineKind;
  blockKey?: string;
  final: boolean;
}

export function outlinePreview(text: string): string {
  return plainText(outlineTextPrefix(text));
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

export function outlineUserBody(msg: DisplayMessage) {
  const firstPart = msg.cydoMetas?.[0];
  return firstPart
    ? (selectSystemUserMessageDisplay(firstPart)?.body ?? {
        text: "",
        markdown: false,
      })
    : {
        text: canonicalUserTextFromDisplayMessage(msg),
        markdown: !!msg.isSynthetic,
      };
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

function outlineUserBadge(flags: Parameters<typeof messageBadges>[0]) {
  const badges = messageBadges(flags);
  return (
    badges.find((badge) => badge.nativeOrigin) ??
    badges.find(
      ({ class: name }) => name === "steering" || name === "synthetic",
    )
  );
}

const blockPreviews = new WeakMap<Block, string>();

export function resolveHistoryOrigin(
  { messages, blocks }: Pick<TaskState, "messages" | "blocks">,
  origin: number,
): { messageKey: string; blockKey?: string } | undefined {
  for (const msg of messages) {
    if (msg.parentToolUseId || msg.isSidechain) continue;
    if (msg.type === "user") {
      const seq = Array.isArray(msg.seq) ? msg.seq[0] : msg.seq;
      if (
        !msg.pending &&
        !msg.isMeta &&
        !msg.isCompactSummary &&
        (msg.originSeq ?? seq) === origin
      )
        return { messageKey: msg.id };
    } else if (msg.type === "assistant") {
      for (const key of msg.blockIds ?? []) {
        const block = blocks.get(key);
        if (
          block?.type === "tool_use" &&
          !block.isSidechain &&
          block.originSeq === origin
        )
          return { messageKey: msg.id, blockKey: key };
      }
    }
  }
}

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

      const firstPart = msg.cydoMetas?.[0];
      const cydoLabel = firstPart && systemMessageLabel(firstPart);
      const { text, markdown } = outlineUserBody(msg);
      const labelIsPreview = !!cydoLabel && isOutlineWhitespaceOnly(text);
      entries.push({
        kind: "user",
        origin: msg.originSeq ?? seq,
        originKind: "user",
        badge: outlineUserBadge(msg),
        cydoLabel,
        cydoLabelIsPreview: labelIsPreview,
        preview:
          markdown && !labelIsPreview
            ? outlinePreview(text)
            : singleLinePreview(
                outlineTextPrefix(labelIsPreview ? cydoLabel : text),
              ),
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
          if (!questions.length) continue;
          entries.push({
            kind: "agent",
            origin: block.originSeq!,
            originKind: "question",
            questionCount: questions.length,
            preview: outlinePreview(questions[0]!.question),
            key,
            messageKey: msg.id,
            blockKey: key,
            final: false,
          });
          if (!comment && !answers.some((answer) => answer !== null)) continue;
          entries.push({
            kind: "user",
            origin: block.originSeq!,
            originKind: "answer",
            preview: singleLinePreview(
              outlineTextPrefix(outlineAnswerText(ask)),
            ),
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
          preview = outlinePreview(block.text);
          blockPreviews.set(block, preview);
        }
        if (!preview) continue;
        entries.push({
          kind: "agent",
          origin: block.originSeq!,
          originKind: "agent",
          preview,
          key,
          messageKey: msg.id,
          blockKey: key,
          final: false,
        });
      }
    }
  }
  return withFinal(entries);
}

const prefixProjections = new WeakMap<
  readonly HistoryOutlineEntry[],
  ConversationOutlineEntry[]
>();
const prefixEntryProjections = new WeakMap<
  HistoryOutlineEntry,
  ConversationOutlineEntry | null
>();

function projectPrefixEntry(entry: HistoryOutlineEntry) {
  const cached = prefixEntryProjections.get(entry);
  if (cached !== undefined) return cached;
  const preview = entry.markdown
    ? plainText(entry.text)
    : singleLinePreview(entry.text);
  const projected: ConversationOutlineEntry | null =
    entry.kind === "agent" && !preview
      ? null
      : {
          kind:
            entry.kind === "user" || entry.kind === "answer" ? "user" : "agent",
          origin: entry.origin,
          originKind: entry.kind,
          key: `outline-prefix:${entry.kind}:${entry.origin}`,
          preview,
          badge:
            entry.kind === "user"
              ? outlineUserBadge({
                  type: "user",
                  isSteering: entry.steering,
                  isSynthetic: entry.synthetic,
                  nativeOrigin: entry.native_origin,
                })
              : undefined,
          cydoLabel: entry.label || undefined,
          cydoLabelIsPreview: entry.label_is_preview,
          questionCount:
            entry.kind === "question" ? entry.question_count : undefined,
          final: false,
        };
  prefixEntryProjections.set(entry, projected);
  return projected;
}

// Compare the joined projection to full replay in
// tests/harness/conversation-outline-window.test.ts.
export function wholeTaskOutline(
  prefix: readonly HistoryOutlineEntry[],
  rows: readonly ConversationOutlineEntry[],
): ConversationOutlineEntry[] {
  let entries = prefixProjections.get(prefix);
  if (entries === undefined) {
    entries = prefix.map(projectPrefixEntry).filter((entry) => entry !== null);
    prefixProjections.set(prefix, entries);
  }
  return withFinal([...entries, ...rows]);
}

function withFinal(entries: ConversationOutlineEntry[]) {
  return entries.map((entry, index) => {
    const final =
      entry.kind === "agent" && entries[index + 1]?.kind !== "agent";
    return final === entry.final ? entry : { ...entry, final };
  });
}
