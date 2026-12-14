import type { DisplayMessage } from "../types";

interface MessageBadge {
  class: string;
  label: string;
  title?: string;
}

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
    | "isSidechain"
    | "model"
    | "retracted"
  >,
): MessageBadge[] {
  const badges: MessageBadge[] = [];
  if (msg.type === "user") {
    if (msg.isCompactSummary) {
      badges.push({ class: "compact-summary", label: "compact summary" });
    }
    if (msg.isMeta) {
      if (msg.metaKinds?.length) {
        for (const kind of msg.metaKinds) {
          badges.push({ class: "meta meta-kind", label: kind });
        }
      } else {
        badges.push({ class: "meta", label: "meta" });
      }
    } else if (msg.isSteering) {
      badges.push({ class: "steering", label: "steering" });
    }
    if (msg.removed) {
      badges.push({ class: "removed", label: "not delivered" });
    }
    if (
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

export function MessageBadges({ message }: { message: DisplayMessage }) {
  const badges = messageBadges(message);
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
