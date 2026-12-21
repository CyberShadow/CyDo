import type { DisplayMessage } from "../types";

interface MessageBadge {
  class: string;
  label: string;
  title?: string;
  nativeOrigin?: true;
}

const nativeOriginLabels = new Map([
  ["parent_agent", "parent agent"],
  ["peer", "peer"],
  ["coordinator", "coordinator"],
  ["task-notification", "task notification"],
  ["subagent", "subagent"],
]);

export function isSyntheticAssistant(
  msg: Pick<DisplayMessage, "model">,
): boolean {
  return msg.model === "<synthetic>";
}

export function messageBadges(
  msg: Pick<
    DisplayMessage,
    | "type"
    | "isCompactSummary"
    | "isMeta"
    | "metaKinds"
    | "isSteering"
    | "removed"
    | "isSynthetic"
    | "nativeOrigin"
    | "isSidechain"
    | "model"
    | "retracted"
    | "outboxRow"
  >,
): MessageBadge[] {
  const badges: MessageBadge[] = [];
  if (msg.type === "user") {
    const origin = msg.nativeOrigin;
    const originLabel = origin && (nativeOriginLabels.get(origin) ?? origin);
    const originBadge: MessageBadge | undefined = originLabel
      ? { class: "meta meta-kind", label: originLabel, nativeOrigin: true }
      : undefined;
    if (msg.isCompactSummary) {
      badges.push({ class: "compact-summary", label: "compact summary" });
    }
    if (msg.isMeta) {
      const beforeMetaKinds = badges.length;
      for (const kind of msg.metaKinds ?? []) {
        if (kind && kind !== origin && kind !== originLabel) {
          badges.push({ class: "meta meta-kind", label: kind });
        }
      }
      if (!originBadge && badges.length === beforeMetaKinds) {
        badges.push({ class: "meta", label: "meta" });
      }
    } else if (msg.isSteering) {
      badges.push({ class: "steering", label: "steering" });
    }
    if (msg.outboxRow?.label) {
      badges.push({ class: "pending", label: msg.outboxRow.label });
    }
    if (msg.removed) {
      badges.push({ class: "removed", label: "not delivered" });
    }
    if (originBadge) {
      badges.push(originBadge);
    } else if (
      msg.isSynthetic &&
      !msg.isMeta &&
      !msg.isSteering &&
      !msg.isCompactSummary
    ) {
      badges.push({ class: "synthetic", label: "synthetic" });
    }
  } else if (msg.type === "assistant") {
    if (msg.isSidechain) {
      badges.push({ class: "sidechain", label: "sub-agent" });
    }
    if (isSyntheticAssistant(msg)) {
      badges.push({ class: "synthetic", label: "synthetic" });
    }
    if (msg.retracted) {
      badges.push({
        class: "retracted",
        label: "retracted",
        title: "Withdrawn by the agent: the model no longer sees this response",
      });
    }
  }
  return badges;
}

export function MessageBadges({ badges }: { badges: MessageBadge[] }) {
  if (badges.length === 0) return null;

  return (
    <div class="message-meta">
      {badges.map((badge) => (
        <span
          class={`meta-badge ${badge.class}`}
          title={badge.title}
          key={`${badge.class}:${badge.label}`}
        >
          {badge.label}
        </span>
      ))}
    </div>
  );
}
