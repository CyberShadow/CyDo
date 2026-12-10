import type { AttentionProject } from "../generated/protocol";
import { taskPath } from "../routing";
import { serverPrefix } from "../serverEndpoints";

export const notificationRelayPath = `${serverPrefix}/notification-relay`;

export type NotificationTarget = {
  tid: number;
  project: AttentionProject | null;
};
export type NotificationTask = NotificationTarget & {
  title: string;
  body: string;
};

export type RelayRequest =
  | { type: "show" | "update"; task: NotificationTask }
  | { type: "dismiss"; tid: number }
  | { type: "reconcile"; tids: number[] };

const outcomes = [
  "shown",
  "suppressed",
  "denied",
  "updated",
  "gone",
  "closed",
] as const;
export type RelayResponse = (typeof outcomes)[number];

export function notificationTag(tid: number) {
  return `cydo-${tid}`;
}

export function notificationTaskPath({ tid, project }: NotificationTarget) {
  return taskPath(project?.workspace ?? null, project?.name ?? null, tid);
}

export function record(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value))
    throw new Error("Expected an object");
  return value as Record<string, unknown>;
}

function exactKeys(value: Record<string, unknown>, ...keys: string[]) {
  if (
    Object.keys(value).length !== keys.length ||
    keys.some((key) => !Object.hasOwn(value, key))
  )
    throw new Error(`Expected fields: ${keys.join(", ")}`);
}

export function parseTid(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0)
    throw new Error("Expected a positive task ID");
  return value;
}

export function parseString(value: unknown): string {
  if (typeof value !== "string") throw new Error("Expected a string");
  return value;
}

export function parseProject(value: unknown): AttentionProject | null {
  if (value === null) return null;
  const project = record(value);
  exactKeys(project, "workspace", "name");
  const workspace = parseString(project.workspace);
  const name = parseString(project.name);
  if (!workspace || !name)
    throw new Error("Expected a non-empty workspace and project name");
  return { workspace, name };
}

export function parseNotificationTarget(value: unknown): NotificationTarget {
  const target = record(value);
  exactKeys(target, "tid", "project");
  return { tid: parseTid(target.tid), project: parseProject(target.project) };
}

export function parseRelayRequest(value: unknown): RelayRequest {
  const request = record(value);
  switch (request.type) {
    case "show":
    case "update": {
      exactKeys(request, "type", "task");
      const task = record(request.task);
      exactKeys(task, "tid", "title", "body", "project");
      return {
        type: request.type,
        task: {
          tid: parseTid(task.tid),
          title: parseString(task.title),
          body: parseString(task.body),
          project: parseProject(task.project),
        },
      };
    }
    case "dismiss":
      exactKeys(request, "type", "tid");
      return { type: "dismiss", tid: parseTid(request.tid) };
    case "reconcile":
      exactKeys(request, "type", "tids");
      if (!Array.isArray(request.tids))
        throw new Error("Expected an array of task IDs");
      return { type: "reconcile", tids: request.tids.map(parseTid) };
    default:
      throw new Error("Unknown notification relay request");
  }
}

export function parseRelayResponse(value: unknown): RelayResponse {
  const outcome = outcomes.find((candidate) => candidate === value);
  if (!outcome) throw new Error("Unknown notification relay response");
  return outcome;
}

export function parsePageMessage(value: unknown) {
  const message = record(value);
  if (message.type === "focused" || message.type === "signed-out") {
    exactKeys(message, "type");
    return { type: message.type } as const;
  }
  if (message.type === "route") {
    exactKeys(message, "type", "path");
    const path = parseString(message.path);
    if (
      !path.startsWith("/") ||
      new URL(path, "https://cydo.invalid").pathname !== path
    )
      throw new Error("Expected a notification route pathname");
    return { type: message.type, path } as const;
  }
  throw new Error("Unknown notification page message");
}

export type OpenTaskMessage = NotificationTarget & { type: "open-task" };

export function parseSwMessage(value: unknown): OpenTaskMessage {
  const message = record(value);
  exactKeys(message, "type", "tid", "project");
  if (message.type !== "open-task")
    throw new Error("Unknown notification Service Worker message");
  return {
    type: message.type,
    tid: parseTid(message.tid),
    project: parseProject(message.project),
  };
}
