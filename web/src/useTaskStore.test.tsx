// @vitest-environment jsdom
import { useEffect, useLayoutEffect } from "preact/hooks";
import { renderToString } from "preact-render-to-string";
import { expect, it, vi } from "vitest";
import { TaskStore } from "./taskStore";
import { ownedRoots } from "./test-support/preactAct";
import { makeTaskState, type TaskState } from "./types";
import { useLayoutExternalStore } from "./useLayoutExternalStore";
import { TaskStoreContext, useTaskProjection } from "./useTaskStore";

const roots = ownedRoots();
const taskTitle = (task: TaskState) => task.title;

function TaskTitle({ uuid }: { uuid: string }) {
  return <span>{useTaskProjection(uuid, taskTitle)}</span>;
}

it("shows a layout-phase task publication before sibling passive effects on mount", () => {
  const root = roots.create();
  const store = new TaskStore();
  const task = makeTaskState(1, false, false, "Before publication");
  store.publish([[task.uuid, task]], "always");
  const titleAtPublication = vi.fn();
  const titleAtPassiveEffect = vi.fn();

  function PublishTask() {
    useLayoutEffect(() => {
      titleAtPublication(root.textContent);
      store.publish(
        [[task.uuid, { ...task, title: "After publication" }]],
        "always",
      );
    }, []);
    return null;
  }

  function ObserveTitle() {
    useEffect(() => {
      titleAtPassiveEffect(root.textContent);
    }, []);
    return null;
  }

  roots.render(
    <TaskStoreContext.Provider value={store}>
      <TaskTitle uuid={task.uuid} />
      <PublishTask />
      <ObserveTitle />
    </TaskStoreContext.Provider>,
    root,
  );

  expect(titleAtPublication).toHaveBeenCalledExactlyOnceWith(
    "Before publication",
  );
  // act drains passive effects too, so checking only the final DOM misses the lag.
  expect(titleAtPassiveEffect).toHaveBeenCalledExactlyOnceWith(
    "After publication",
  );
});

it("renders the current task projection synchronously on the server", () => {
  const store = new TaskStore();
  const task = makeTaskState(1, false, false, "Server snapshot");
  store.publish([[task.uuid, task]], "always");

  expect(
    renderToString(
      <TaskStoreContext.Provider value={store}>
        <TaskTitle uuid={task.uuid} />
      </TaskStoreContext.Provider>,
    ),
  ).toBe("<span>Server snapshot</span>");
});

type Subscribe = (listener: () => void) => () => void;

function Snapshot({
  subscribe,
  getSnapshot,
}: {
  subscribe: Subscribe;
  getSnapshot: () => string;
}) {
  return <span>{useLayoutExternalStore(subscribe, getSnapshot)}</span>;
}

it("replaces a changed subscription and reads the snapshot after attaching", () => {
  const root = roots.create();
  let snapshot = "Initial snapshot";
  const getSnapshot = () => snapshot;
  const unsubscribe = vi.fn();
  const subscribeFirst = () => unsubscribe;
  const subscribeSecond = () => {
    snapshot = "Snapshot at attachment";
    return () => {};
  };

  roots.render(
    <Snapshot subscribe={subscribeFirst} getSnapshot={getSnapshot} />,
    root,
  );
  expect(root.textContent).toBe("Initial snapshot");

  roots.render(
    <Snapshot subscribe={subscribeSecond} getSnapshot={getSnapshot} />,
    root,
  );
  expect(unsubscribe).toHaveBeenCalledTimes(1);
  expect(root.textContent).toBe("Snapshot at attachment");
});

it("uses the replacement snapshot getter when subscribing notifies synchronously", () => {
  const root = roots.create();
  let detached = false;
  const readPrevious = vi.fn(() => {
    if (detached) throw new Error("snapshot requested after source detached");
    return "Previous source";
  });
  const unsubscribe = vi.fn(() => {
    detached = true;
  });
  const subscribePrevious = () => unsubscribe;
  let snapshot = "Before attachment";
  const readReplacement = () => snapshot;
  const subscribeReplacement: Subscribe = (listener) => {
    expect(unsubscribe).toHaveBeenCalledTimes(1);
    snapshot = "Replacement source";
    listener();
    return () => {};
  };

  roots.render(
    <Snapshot subscribe={subscribePrevious} getSnapshot={readPrevious} />,
    root,
  );
  readPrevious.mockClear();
  roots.render(
    <Snapshot subscribe={subscribeReplacement} getSnapshot={readReplacement} />,
    root,
  );

  expect(readPrevious).not.toHaveBeenCalled();
  expect(root.textContent).toBe("Replacement source");
});
