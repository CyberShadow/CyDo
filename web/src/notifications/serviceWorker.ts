import { FocusHistory } from "./focusHistory";
import { idbFocusStore } from "./idbFocusStore";
import { notificationRelayPath } from "./relay";
import {
  handleNotificationClick,
  handlePageMessage,
  respondToRelay,
  type NotificationEnvironment,
} from "./serviceWorkerHandlers";

interface ExtendableEvent {
  waitUntil(promise: Promise<unknown>): void;
}

interface NotificationServiceWorker {
  registration: NotificationEnvironment["registration"];
  clients: Pick<NotificationEnvironment, "matchAll" | "openWindow">;
  skipWaiting(): Promise<void>;
  addEventListener(
    type: "notificationclick",
    listener: (event: ExtendableEvent & { notification: Notification }) => void,
  ): void;
  addEventListener(
    type: "install",
    listener: (event: ExtendableEvent) => void,
  ): void;
  addEventListener(
    type: "fetch",
    listener: (event: {
      request: Request;
      respondWith(response: Promise<Response>): void;
    }) => void,
  ): void;
  addEventListener(
    type: "message",
    listener: (
      event: ExtendableEvent & {
        source: Parameters<typeof handlePageMessage>[0];
        data: unknown;
      },
    ) => void,
  ): void;
}

const worker = self as unknown as NotificationServiceWorker;
const env: NotificationEnvironment = {
  registration: worker.registration,
  matchAll: (options) => worker.clients.matchAll(options),
  openWindow: (url) => worker.clients.openWindow(url),
  permission: () => Notification.permission,
  history: new FocusHistory(idbFocusStore()),
};

worker.addEventListener("install", (event) => {
  event.waitUntil(worker.skipWaiting());
});
worker.addEventListener("fetch", (event) => {
  if (
    event.request.method === "POST" &&
    new URL(event.request.url).pathname === notificationRelayPath
  )
    event.respondWith(respondToRelay(event.request, env));
});
worker.addEventListener("message", (event) => {
  event.waitUntil(handlePageMessage(event.source, event.data, env.history));
});

worker.addEventListener("notificationclick", (event) => {
  event.waitUntil(handleNotificationClick(event.notification, env));
});
