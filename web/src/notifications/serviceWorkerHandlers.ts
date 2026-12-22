import { serverPrefix } from "../serverEndpoints";
import type { FocusHistory } from "./focusHistory";
import {
  notificationTag,
  parseNotificationTarget,
  parsePageMessage,
  parseRelayRequest,
  type NotificationTask,
  type RelayRequest,
  type RelayResponse,
} from "./relay";

export interface CydoWindow {
  id: string;
  url: string;
  focused: boolean;
}

interface DisplayedNotification {
  close(): void;
  data: unknown;
}

export interface NotificationEnvironment {
  registration: {
    showNotification(
      title: string,
      options: NotificationOptions,
    ): Promise<void>;
    getNotifications(
      options?: GetNotificationOptions,
    ): Promise<readonly DisplayedNotification[]>;
  };
  matchAll(options: {
    type: "window";
    includeUncontrolled: true;
  }): Promise<readonly CydoWindow[]>;
  permission(): NotificationPermission;
  history: FocusHistory;
}

async function listCydoWindows(env: NotificationEnvironment) {
  const windows = await env.matchAll({
    type: "window",
    includeUncontrolled: true,
  });
  return (await env.history.rank(windows)).filter(
    ({ path }) => !path.startsWith(`${serverPrefix}/`),
  );
}

function display(task: NotificationTask, env: NotificationEnvironment) {
  const { tid, project, title, body } = task;
  return env.registration.showNotification(title, {
    body,
    tag: notificationTag(tid),
    icon: "/icon-192.png",
    data: { tid, project },
  });
}

export async function handleRelayRequest(
  request: RelayRequest,
  env: NotificationEnvironment,
): Promise<RelayResponse> {
  const { registration } = env;
  switch (request.type) {
    case "show":
      if (env.permission() !== "granted") return "denied";
      if ((await listCydoWindows(env)).some(({ client }) => client.focused))
        return "suppressed";
      await display(request.task, env);
      return "shown";
    case "update":
      if (
        !(
          await registration.getNotifications({
            tag: notificationTag(request.task.tid),
          })
        ).length
      )
        return "gone";
      await display(request.task, env);
      return "updated";
    case "dismiss":
      for (const notification of await registration.getNotifications({
        tag: notificationTag(request.tid),
      }))
        notification.close();
      return "closed";
    case "reconcile": {
      const current = new Set(request.tids);
      for (const notification of await registration.getNotifications()) {
        if (!current.has(parseNotificationTarget(notification.data).tid))
          notification.close();
      }
      return "closed";
    }
  }
}

export async function respondToRelay(
  request: Request,
  env: NotificationEnvironment,
) {
  let parsed: RelayRequest;
  try {
    parsed = parseRelayRequest(await request.json());
  } catch (error) {
    return new Response(String(error), { status: 400 });
  }
  try {
    return Response.json(await handleRelayRequest(parsed, env));
  } catch (error) {
    console.error("[CyDo] notification handler failed", parsed, error);
    return new Response(String(error), { status: 500 });
  }
}

export function handlePageMessage(
  source: { type: string; id: string } | null,
  data: unknown,
  history: FocusHistory,
) {
  if (source?.type !== "window")
    throw new Error("Expected a notification message from a window");
  const message = parsePageMessage(data);
  return message.type === "focused"
    ? history.recordFocus(source.id)
    : history.recordPath(source.id, message.path);
}
