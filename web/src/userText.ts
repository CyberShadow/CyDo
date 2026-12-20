import type { AgnosticEvent } from "./protocol";
import type { CydoMeta, DisplayMessage } from "./types";

type UserTextBlock = { type: string; text?: string };

export function systemMessageLabel({ label, tid }: CydoMeta): string {
  return tid === undefined ? label : `${label} ${tid}`;
}

function getBodyVarValue(cydoMeta?: CydoMeta): string | undefined {
  const bodyVar = cydoMeta?.bodyVar;
  if (!bodyVar) return undefined;
  const bodyValue = cydoMeta.vars?.[bodyVar];
  if (typeof bodyValue === "string") return bodyValue;
  return undefined;
}

export function canonicalUserTextFromContentAndMeta(
  content: UserTextBlock[] | undefined,
  cydoMetas?: CydoMeta[],
): string {
  const bodyVarValue = getBodyVarValue(cydoMetas?.[0]);
  if (bodyVarValue) return bodyVarValue;
  if (!content || content.length === 0) return "";
  return content
    .filter(
      (block): block is { type: string; text: string } =>
        block.type === "text" && typeof block.text === "string",
    )
    .map((block) => block.text)
    .join("");
}

export function canonicalUserTextFromDisplayMessage(
  message: DisplayMessage,
): string {
  return canonicalUserTextFromContentAndMeta(
    message.content,
    message.cydoMetas,
  );
}

export function undoRecoverableText(
  message: DisplayMessage,
): string | undefined {
  const { cydoMetas } = message;
  if (!cydoMetas?.length)
    return (
      message.localCommandRecovery?.command ??
      canonicalUserTextFromDisplayMessage(message)
    );
  if (cydoMetas.length !== 1) return undefined;
  const meta = cydoMetas[0]!;
  return meta.bodyMarkdown ? undefined : getBodyVarValue(meta);
}

export function submissionIdentities(message: DisplayMessage): string[] {
  return [message.uuid, message.nativeSubmissionUuid, message.nonce].filter(
    (identity) => identity !== undefined,
  );
}

/** Only a stamped user echo confirms a browser submission. */
export function browserSubmissionNonce(
  event: AgnosticEvent,
): string | undefined {
  return event.type === "item/started" && event.item_type === "user_message"
    ? event.browser_nonce
    : undefined;
}
