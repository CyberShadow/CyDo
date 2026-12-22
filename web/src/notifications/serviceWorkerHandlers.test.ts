import { expect, it, vi } from "vitest";
import { FocusHistory } from "./focusHistory";
import {
  handlePageMessage,
  handleRelayRequest,
  respondToRelay,
  type CydoWindow,
  type NotificationEnvironment,
} from "./serviceWorkerHandlers";

const task = {
  tid: 3,
  title: "Review",
  body: "Please reply",
  project: { workspace: "local", name: "project" },
};
const show = { type: "show", task } as const;

function setup(
  windows: CydoWindow[] = [],
  permission: NotificationPermission = "granted",
) {
  const notifications = [3, 4].map((tid) => ({
    tag: `cydo-${tid}`,
    data: { tid, project: null },
    close: vi.fn(),
  }));
  const registration = {
    showNotification: vi.fn(() => Promise.resolve()),
    getNotifications: vi.fn((filter?: GetNotificationOptions) =>
      Promise.resolve(
        notifications.filter(
          ({ tag }) => filter?.tag === undefined || tag === filter.tag,
        ),
      ),
    ),
  };
  const record = vi.fn(() => Promise.resolve());
  const history = new FocusHistory(
    { record, retainAndRead: () => Promise.resolve(new Map()) },
    () => 42,
  );
  const env = {
    registration,
    matchAll: vi
      .fn<NotificationEnvironment["matchAll"]>()
      .mockResolvedValue(windows),
    permission: () => permission,
    history,
  } satisfies NotificationEnvironment;
  return { env, registration, notifications, record };
}

it("shows a tagged notification containing the task target", async () => {
  const { env, registration } = setup([
    { id: "tab", url: "https://cydo.test/", focused: false },
  ]);
  expect(await handleRelayRequest(show, env)).toBe("shown");
  expect(env.matchAll).toHaveBeenCalledWith({
    type: "window",
    includeUncontrolled: true,
  });
  expect(registration.showNotification).toHaveBeenCalledExactlyOnceWith(
    "Review",
    {
      body: "Please reply",
      tag: "cydo-3",
      icon: "/icon-192.png",
      data: { tid: 3, project: task.project },
    },
  );
});

it("suppresses display if any CyDo window is focused", async () => {
  const { env, registration } = setup([
    { id: "background", url: "https://cydo.test/", focused: false },
    { id: "foreground", url: "https://cydo.test/local/project", focused: true },
  ]);
  expect(await handleRelayRequest(show, env)).toBe("suppressed");
  expect(registration.showNotification).not.toHaveBeenCalled();
});

it.each(["default", "denied"] as const)(
  "denies display when permission is %s",
  async (permission) => {
    const { env, registration } = setup([], permission);
    expect(await handleRelayRequest(show, env)).toBe("denied");
    expect(registration.showNotification).not.toHaveBeenCalled();
  },
);

it("ignores a focused login window", async () => {
  const { env, registration } = setup([
    { id: "login", url: "https://cydo.test/_/auth/login", focused: true },
  ]);
  expect(await handleRelayRequest(show, env)).toBe("shown");
  expect(registration.showNotification).toHaveBeenCalledOnce();
});

it("dismisses only the notification with the task's tag", async () => {
  const { env, notifications } = setup();
  expect(await handleRelayRequest({ type: "dismiss", tid: 3 }, env)).toBe(
    "closed",
  );
  expect(notifications[0]!.close).toHaveBeenCalledOnce();
  expect(notifications[1]!.close).not.toHaveBeenCalled();
});

it("reconciles notifications against the current task IDs", async () => {
  const { env, notifications } = setup();
  expect(await handleRelayRequest({ type: "reconcile", tids: [3] }, env)).toBe(
    "closed",
  );
  expect(notifications[0]!.close).not.toHaveBeenCalled();
  expect(notifications[1]!.close).toHaveBeenCalledOnce();
});

it("re-shows a notification with updated text using the same tag", async () => {
  const { env, registration } = setup();
  expect(
    await handleRelayRequest(
      { type: "update", task: { ...task, body: "New text" } },
      env,
    ),
  ).toBe("updated");
  expect(registration.showNotification).toHaveBeenCalledExactlyOnceWith(
    "Review",
    expect.objectContaining({ body: "New text", tag: "cydo-3" }),
  );
});

it("does not resurrect a gone notification on update", async () => {
  const { env, registration } = setup();
  expect(
    await handleRelayRequest(
      { type: "update", task: { ...task, tid: 5 } },
      env,
    ),
  ).toBe("gone");
  expect(registration.showNotification).not.toHaveBeenCalled();
});

it("rejects an invalid relay request with 400", async () => {
  const { env, registration } = setup();
  const response = await respondToRelay(
    new Request("https://cydo.test/_/notification-relay", {
      method: "POST",
      body: JSON.stringify({
        type: "show",
        task: { ...task, project: { workspace: "", name: "project" } },
      }),
    }),
    env,
  );
  expect(response.status).toBe(400);
  expect(registration.showNotification).not.toHaveBeenCalled();
});

it("accepts a relay task without a project", async () => {
  const { env, registration } = setup();
  const response = await respondToRelay(
    new Request("https://cydo.test/_/notification-relay", {
      method: "POST",
      body: JSON.stringify({ type: "show", task: { ...task, project: null } }),
    }),
    env,
  );
  expect(response.ok).toBe(true);
  expect(await response.json()).toBe("shown");
  expect(registration.showNotification).toHaveBeenCalledExactlyOnceWith(
    "Review",
    expect.objectContaining({ data: { tid: 3, project: null } }),
  );
});

it("records the source window on a focused message", async () => {
  const { env, record } = setup();
  await handlePageMessage(
    { type: "window", id: "tab" },
    { type: "focused" },
    env.history,
  );
  expect(record).toHaveBeenCalledExactlyOnceWith("tab", { focusTime: 42 });
});

it.each([
  [{ type: "window", id: "tab" }, { type: "blurred" }],
  [{ type: "worker", id: "worker" }, { type: "focused" }],
  [null, { type: "focused" }],
] as const)("rejects an invalid focus message from %j", (source, message) => {
  const { env, record } = setup();
  expect(() => handlePageMessage(source, message, env.history)).toThrow();
  expect(record).not.toHaveBeenCalled();
});
