// @vitest-environment jsdom
import { LocationProvider } from "preact-iso";
import { TaskStore } from "./taskStore";
import { ownedRoots } from "./test-support/preactAct";
import { NotificationEffects } from "./useNotifications";
import { TaskStoreContext } from "./useTaskStore";
import { afterEach, expect, it, vi } from "vitest";
import { act } from "preact/test-utils";

const roots = ownedRoots();

function mountNotificationEffects(startWorkers = async () => {}) {
  const serviceWorker = document.createDocumentFragment();
  vi.stubGlobal("navigator", { serviceWorker });
  const container = roots.create();
  const store = new TaskStore();
  const render = (signedOut: boolean) => {
    roots.render(
      <LocationProvider>
        <TaskStoreContext.Provider value={store}>
          <NotificationEffects
            activeTaskId={null}
            signedOut={signedOut}
            onDismiss={vi.fn()}
            startWorkers={startWorkers}
          />
        </TaskStoreContext.Provider>
      </LocationProvider>,
      container,
    );
  };
  render(false);
  return { serviceWorker, render };
}

afterEach(() => {
  vi.unstubAllGlobals();
  history.replaceState(null, "", "/");
});

it.each([
  {
    project: { workspace: "local", name: "nested/my project" },
    path: "/local/nested:my%20project/task/3",
  },
  { project: null, path: "/task/3" },
])(
  "routes a Service Worker open-task message to $path",
  ({ project, path }) => {
    const { serviceWorker } = mountNotificationEffects();

    void act(() => {
      serviceWorker.dispatchEvent(
        new MessageEvent("message", {
          data: { type: "open-task", tid: 3, project },
        }),
      );
    });

    expect(location.pathname).toBe(path);
  },
);

it("throws on a malformed Service Worker message without navigating", () => {
  const { serviceWorker } = mountNotificationEffects();
  const errors: unknown[] = [];
  const onError = (event: ErrorEvent) => {
    errors.push(event.error);
    event.preventDefault();
  };
  window.addEventListener("error", onError);
  try {
    serviceWorker.dispatchEvent(
      new MessageEvent("message", {
        data: { type: "open-task", tid: "3", project: null },
      }),
    );
    expect(errors).toEqual([expect.any(Error)]);
    expect(location.pathname).toBe("/");
  } finally {
    window.removeEventListener("error", onError);
  }
});

it("reports the current path again when the page becomes signed out", () => {
  const startWorkers = vi.fn(async () => {});
  const { render } = mountNotificationEffects(startWorkers);
  void act(() => {});
  expect(startWorkers.mock.calls).toEqual([["/", false]]);

  void act(() => {
    render(true);
  });

  expect(startWorkers.mock.calls).toEqual([
    ["/", false],
    ["/", true],
  ]);
});
