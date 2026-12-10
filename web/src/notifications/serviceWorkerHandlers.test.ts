import { expect, it, vi } from "vitest";
import { FocusHistory, type FocusStore } from "./focusHistory";
import {
  handleNotificationClick,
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

function windowClient(id: string, path: string, focused = false) {
  return {
    id,
    url: `https://cydo.test${path}`,
    focused,
    focus: vi.fn(async () => {}),
    postMessage: vi.fn<CydoWindow["postMessage"]>(),
  } satisfies CydoWindow;
}

function setup(
  windows: CydoWindow[] = [],
  permission: NotificationPermission = "granted",
  focusTimes: [string, number][] = [],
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
  const records = new Map<string, Parameters<FocusStore["record"]>[1]>(
    focusTimes.map(([id, focusTime]) => [id, { focusTime }]),
  );
  const record = vi.fn<FocusStore["record"]>((id, change) => {
    records.set(id, { ...records.get(id), ...change });
    return Promise.resolve();
  });
  const history = new FocusHistory(
    { record, retainAndRead: () => Promise.resolve(records) },
    () => 42,
  );
  const env = {
    registration,
    matchAll: vi
      .fn<NotificationEnvironment["matchAll"]>()
      .mockResolvedValue(windows),
    openWindow: vi.fn<NotificationEnvironment["openWindow"]>(() =>
      Promise.resolve(null),
    ),
    permission: () => permission,
    history,
  } satisfies NotificationEnvironment;
  return { env, registration, notifications, record };
}

it("shows a tagged notification containing the task target", async () => {
  const { env, registration } = setup([windowClient("tab", "/")]);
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
    windowClient("background", "/"),
    windowClient("foreground", "/local/project", true),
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
    windowClient("login", "/_/auth/login", true),
  ]);
  expect(await handleRelayRequest(show, env)).toBe("shown");
  expect(registration.showNotification).toHaveBeenCalledOnce();
});

it("ignores a focused signed-out window", async () => {
  const { env, registration } = setup([windowClient("tab", "/", true)]);
  await handlePageMessage(
    { type: "window", id: "tab" },
    { type: "signed-out" },
    env.history,
  );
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
  [
    { type: "window", id: "tab" },
    { type: "signed-out", path: "/" },
  ],
  [{ type: "worker", id: "worker" }, { type: "focused" }],
  [null, { type: "focused" }],
] as const)(
  "rejects an invalid page message from %j: %j",
  (source, message) => {
    const { env, record } = setup();
    expect(() => handlePageMessage(source, message, env.history)).toThrow();
    expect(record).not.toHaveBeenCalled();
  },
);

type ClickWindow = [id: string, path: string, lastFocused?: number];

it.each<{
  name: string;
  windows: ClickWindow[];
  selected: string;
  project: typeof task.project | null;
}>([
  {
    name: "posts the route to the newest task tab before focusing",
    windows: [
      ["project", "/local/project", 40],
      ["older-task", "/local/project/task/3", 10],
      ["newer-task", "/task/3", 20],
    ],
    selected: "newer-task",
    project: task.project,
  },
  {
    name: "prefers the newest matching project tab",
    windows: [
      ["older-project", "/local/project", 10],
      ["other-workspace", "/remote/project", 40],
      ["other-project", "/local/other", 30],
      ["newer-project", "/local/project/task/4", 20],
    ],
    selected: "newer-project",
    project: task.project,
  },
  {
    name: "falls back to the newest CyDo tab",
    windows: [
      ["unknown", "/"],
      ["older", "/", 10],
      ["login", "/_/auth/login", 30],
      ["newer", "/", 20],
    ],
    selected: "newer",
    project: task.project,
  },
  {
    name: "skips project matching for null project",
    windows: [
      ["project-tab", "/local/project", 10],
      ["unscoped-tab", "/", 20],
    ],
    selected: "unscoped-tab",
    project: null,
  },
])("$name", async ({ windows, selected, project }) => {
  const clients = windows.map(([id, path]) => windowClient(id, path));
  const focusTimes = windows.flatMap(([id, , time]): [string, number][] =>
    time === undefined ? [] : [[id, time]],
  );
  const { env } = setup(clients, "granted", focusTimes);
  const notification = { close: vi.fn(), data: { tid: task.tid, project } };

  await handleNotificationClick(notification, env);

  expect(notification.close).toHaveBeenCalledOnce();
  expect(notification.close).toHaveBeenCalledBefore(env.matchAll);
  expect(env.matchAll).toHaveBeenCalledExactlyOnceWith({
    type: "window",
    includeUncontrolled: true,
  });
  expect(env.openWindow).not.toHaveBeenCalled();
  for (const client of clients) {
    expect(client.focus).toHaveBeenCalledTimes(client.id === selected ? 1 : 0);
    if (client.id === selected) {
      expect(client.postMessage).toHaveBeenCalledExactlyOnceWith({
        type: "open-task",
        ...notification.data,
      });
      expect(client.postMessage).toHaveBeenCalledBefore(client.focus);
    } else {
      expect(client.postMessage).not.toHaveBeenCalled();
    }
  }
});

it.each([
  { project: task.project, path: "/local/project/task/3" },
  { project: null, path: "/task/3" },
])("opens $path when there are no CyDo tabs", async ({ project, path }) => {
  const { env } = setup();
  const notification = { close: vi.fn(), data: { tid: task.tid, project } };

  await handleNotificationClick(notification, env);

  expect(notification.close).toHaveBeenCalledOnce();
  expect(notification.close).toHaveBeenCalledBefore(env.openWindow);
  expect(env.openWindow).toHaveBeenCalledExactlyOnceWith(path);
});

it("skips a signed-out task tab for a live tab", async () => {
  const excluded = windowClient("excluded", "/local/project/task/3");
  const live = windowClient("live", "/");
  const { env } = setup([excluded, live], "granted", [
    [excluded.id, 20],
    [live.id, 10],
  ]);
  await handlePageMessage(
    { type: "window", id: excluded.id },
    { type: "signed-out" },
    env.history,
  );
  const target = { tid: task.tid, project: task.project };

  await handleNotificationClick({ close: vi.fn(), data: target }, env);

  expect(live.postMessage).toHaveBeenCalledExactlyOnceWith({
    type: "open-task",
    ...target,
  });
  expect(live.focus).toHaveBeenCalledOnce();
  expect(excluded.postMessage).not.toHaveBeenCalled();
  expect(excluded.focus).not.toHaveBeenCalled();
  expect(env.openWindow).not.toHaveBeenCalled();
});

it("opens a window when every tab is signed out", async () => {
  const tab = windowClient("tab", "/local/project/task/3");
  const { env } = setup([tab]);
  await handlePageMessage(
    { type: "window", id: tab.id },
    { type: "signed-out" },
    env.history,
  );

  await handleNotificationClick(
    { close: vi.fn(), data: { tid: task.tid, project: task.project } },
    env,
  );

  expect(env.openWindow).toHaveBeenCalledExactlyOnceWith(
    "/local/project/task/3",
  );
  expect(tab.postMessage).not.toHaveBeenCalled();
  expect(tab.focus).not.toHaveBeenCalled();
});

it.each([
  {
    stale: "/local/project/task/3",
    reported: "/local/project",
    competitor: "/local/project",
    competitorWins: true,
  },
  {
    stale: "/local/project",
    reported: "/local/project/task/3",
    competitor: "/local/project",
    competitorWins: false,
  },
  {
    stale: "/local/other",
    reported: "/local/project",
    competitor: "/local/other",
    competitorWins: false,
  },
  {
    stale: "/local/project",
    reported: "/local/other",
    competitor: "/local/other",
    competitorWins: true,
  },
  {
    stale: "/_/auth/login",
    reported: "/local/project",
    competitor: "/",
    competitorWins: false,
  },
  {
    stale: "/local/project",
    reported: "/_/auth/login",
    competitor: "/",
    competitorWins: true,
  },
])(
  "routes using the reported pathname $reported over stale $stale",
  async ({ stale, reported, competitor, competitorWins }) => {
    const tab = windowClient("tab", stale);
    const recent = windowClient("recent", competitor);
    const records = new Map([
      [tab.id, { focusTime: 10, path: reported }],
      [recent.id, { focusTime: 20 }],
    ]);
    const { env } = setup([tab, recent]);
    env.history = new FocusHistory({
      record: () => Promise.resolve(),
      retainAndRead: () => Promise.resolve(records),
    });
    const selected = competitorWins ? recent : tab;
    const other = competitorWins ? tab : recent;
    const target = { tid: task.tid, project: task.project };

    await handleNotificationClick({ close: vi.fn(), data: target }, env);

    expect(selected.postMessage).toHaveBeenCalledExactlyOnceWith({
      type: "open-task",
      ...target,
    });
    expect(selected.postMessage).toHaveBeenCalledBefore(selected.focus);
    expect(other.postMessage).not.toHaveBeenCalled();
  },
);
