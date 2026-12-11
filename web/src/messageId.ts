import type { TaskState } from "./types";

export function browserSubmissionMessageId(nonce: string): string {
  return `user-nonce-${nonce}`;
}

export function mintMessageId(
  task: Pick<TaskState, "msgIdCounter" | "messageIdEpoch">,
  prefix: string,
  seq?: number,
): string {
  if (seq !== undefined) return `${prefix}-${task.messageIdEpoch}-${seq}`;
  return `${prefix}-local-${++task.msgIdCounter}`;
}
