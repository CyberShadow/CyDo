import { afterEach, beforeEach, expect, it, vi } from "vitest";

const { constructWorker, startPort } = vi.hoisted(() => ({
  constructWorker: vi.fn(),
  startPort: vi.fn(),
}));

vi.mock("./notifications/attentionWorker?sharedworker", () => ({
  default: class {
    port = { start: startPort };
    constructor(options: unknown) {
      constructWorker(options);
    }
  },
}));

vi.mock("./notifications/serviceWorker?worker&url", () => ({
  default: "/_/assets/serviceWorker.js",
}));

class TestServiceWorker extends EventTarget {
  postMessage = vi.fn();

  constructor(
    readonly scriptURL: string,
    public state: ServiceWorkerState,
  ) {
    super();
  }

  changeState(state: ServiceWorkerState) {
    this.state = state;
    this.dispatchEvent(new Event("statechange"));
  }
}

async function setup({
  focused = false,
  missing,
}: { focused?: boolean; missing?: "serviceWorker" | "SharedWorker" } = {}) {
  const window = new EventTarget();
  const location = new URL("https://cydo.test/");
  const candidate = new TestServiceWorker(
    new URL("/_/assets/serviceWorker.js", location).href,
    "activated",
  );
  const registration: {
    active: TestServiceWorker;
    installing: TestServiceWorker | null;
    waiting: TestServiceWorker | null;
  } = {
    active: candidate,
    installing: null,
    waiting: null,
  };
  const register = vi
    .fn<() => Promise<typeof registration | undefined>>()
    .mockResolvedValue(registration);
  vi.stubGlobal("location", location);
  vi.stubGlobal("window", window);
  vi.stubGlobal("document", { hasFocus: () => focused });
  vi.stubGlobal(
    "navigator",
    missing === "serviceWorker" ? {} : { serviceWorker: { register } },
  );
  vi.stubGlobal(
    "SharedWorker",
    missing === "SharedWorker" ? undefined : constructWorker,
  );
  const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  const error = vi.spyOn(console, "error").mockImplementation(() => {});
  const { startNotificationWorkers } = await import("./notifications/start");
  return {
    startNotificationWorkers,
    registration,
    candidate,
    register,
    window,
    warn,
    error,
  };
}

beforeEach(() => {
  vi.resetModules();
  vi.clearAllMocks();
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it("waits for the registered script to replace the older active worker", async () => {
  const { candidate, registration, startNotificationWorkers } = await setup();
  registration.active = new TestServiceWorker(
    "https://cydo.test/_/assets/old.js",
    "activated",
  );
  candidate.state = "installing";
  registration.installing = candidate;
  const startup = startNotificationWorkers("/", false);
  await Promise.resolve();
  candidate.changeState("installed");
  await Promise.resolve();
  expect(constructWorker).not.toHaveBeenCalled();

  registration.active = candidate;
  candidate.changeState("activated");
  await startup;
  expect(constructWorker).toHaveBeenCalledExactlyOnceWith({
    name: "cydo-notifications",
  });
  expect(startPort).toHaveBeenCalledOnce();
});

it("logs a redundant installation without starting the SharedWorker", async () => {
  const { candidate, registration, startNotificationWorkers, error } =
    await setup();
  registration.active = new TestServiceWorker(
    "https://cydo.test/_/assets/old.js",
    "activated",
  );
  candidate.state = "installing";
  registration.installing = candidate;
  const startup = startNotificationWorkers("/", false);
  await Promise.resolve();
  candidate.changeState("redundant");
  await startup;
  expect(error).toHaveBeenCalledExactlyOnceWith(
    expect.stringContaining("startup failed"),
    new Error("Notification Service Worker was superseded"),
  );
  expect(constructWorker).not.toHaveBeenCalled();
});

it.each(["serviceWorker", "SharedWorker"] as const)(
  "warns once when %s is unavailable",
  async (missing) => {
    const { startNotificationWorkers, warn, register } = await setup({
      missing,
    });
    await startNotificationWorkers("/", false);
    await startNotificationWorkers("/", false);
    expect(warn).toHaveBeenCalledExactlyOnceWith(
      expect.stringContaining(missing),
    );
    expect(register).not.toHaveBeenCalled();
    expect(constructWorker).not.toHaveBeenCalled();
  },
);

it("logs an undefined registration and resolves startup", async () => {
  const { register, startNotificationWorkers, error } = await setup();
  register.mockResolvedValue(undefined);
  await expect(startNotificationWorkers("/", false)).resolves.toBeUndefined();
  expect(error).toHaveBeenCalledExactlyOnceWith(
    expect.stringContaining("startup failed"),
    expect.any(Error),
  );
  expect(constructWorker).not.toHaveBeenCalled();
});

it.each([true, false])(
  "reports focus at startup only if focused (%s) and on a focus event",
  async (focused) => {
    const { candidate, startNotificationWorkers, window } = await setup({
      focused,
    });
    await startNotificationWorkers("/", false);
    const initialMessages = [
      ...(focused ? [[{ type: "focused" }]] : []),
      [{ type: "route", path: "/" }],
    ];
    expect(candidate.postMessage.mock.calls).toEqual(initialMessages);
    window.dispatchEvent(new Event("focus"));
    expect(candidate.postMessage.mock.calls).toEqual([
      ...initialMessages,
      [{ type: "focused" }],
    ]);
  },
);

it("reports the initial and subsequent route paths through one registration", async () => {
  const { candidate, register, startNotificationWorkers } = await setup();
  await startNotificationWorkers("/local/project/task/3", false);
  await startNotificationWorkers("/local/project", false);
  expect(register).toHaveBeenCalledOnce();
  expect(candidate.postMessage.mock.calls).toEqual([
    [{ type: "route", path: "/local/project/task/3" }],
    [{ type: "route", path: "/local/project" }],
  ]);
});

it("reports signed-out before the route once a pending startup completes", async () => {
  const { candidate, registration, startNotificationWorkers } = await setup();
  registration.active = new TestServiceWorker(
    "https://cydo.test/_/assets/old.js",
    "activated",
  );
  candidate.state = "installing";
  registration.installing = candidate;
  const signedIn = startNotificationWorkers("/local/project", false);
  const signedOut = startNotificationWorkers("/local/project", true);
  await Promise.resolve();
  expect(candidate.postMessage).not.toHaveBeenCalled();

  registration.active = candidate;
  candidate.changeState("activated");
  await Promise.all([signedIn, signedOut]);
  expect(candidate.postMessage.mock.calls).toEqual([
    [{ type: "route", path: "/local/project" }],
    [{ type: "signed-out" }],
    [{ type: "route", path: "/local/project" }],
  ]);
});
