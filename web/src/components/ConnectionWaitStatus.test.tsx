// @vitest-environment jsdom
import { render } from "preact";
import { act } from "preact/test-utils";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { ConnectionWait } from "../connection";
import {
  ConnectionWaitStatus,
  ConnectionWaitTitle,
} from "./ConnectionWaitStatus";

let root: HTMLDivElement;

beforeEach(() => {
  vi.useFakeTimers();
  root = document.createElement("div");
});

afterEach(() => {
  void act(() => {
    render(null, root);
  });
  vi.useRealTimers();
});

function show(wait: ConnectionWait | null) {
  void act(() => {
    render(<ConnectionWaitStatus wait={wait} />, root);
  });
}

const stage = () => root.querySelector(".connection-stage")?.textContent;

function advance(ms: number) {
  void act(() => {
    vi.advanceTimersByTime(ms);
  });
}

it.each([
  [null, "Connecting…"],
  ["connecting", "Connecting…"],
  ["reading", "Reading the saved task list…"],
  ["unreachable", "Server not reachable, retrying…"],
  ["opening", "Server is up, opening the live connection…"],
  ["delayed", "Server is up, opening the live connection…"],
] as const)("describes the %s stage", (name, text) => {
  show(name && { stage: name, since: performance.now() });
  expect(stage()).toBe(text);
});

it("shows the elapsed time only after a few seconds, counting from the start of the wait", () => {
  show({ stage: "connecting", since: performance.now() });
  advance(2000);
  expect(stage()).toBe("Connecting…");
  advance(1000);
  expect(stage()).toBe("Connecting… 3s");
  show({ stage: "unreachable", since: 0 });
  expect(stage()).toBe("Server not reachable, retrying… 3s");
  advance(62_000);
  expect(stage()).toBe("Server not reachable, retrying… 1m 5s");
});

it("keeps counting when the wall clock steps back", () => {
  show({ stage: "connecting", since: performance.now() });
  advance(3000);
  vi.setSystemTime(Date.now() - 3_600_000);
  advance(1000);
  expect(stage()).toBe("Connecting… 4s");
});

it.each([
  ["connecting", "Connecting…", "Connecting… 3s"],
  [
    "reading",
    "Reading the saved task list…",
    "Reading the saved task list… 3s",
  ],
  [
    "unreachable",
    "Server not reachable, retrying…",
    "Server not reachable, retrying… 3s",
  ],
  [
    "opening",
    "Server is up, opening the live connection…",
    "Server is up, opening the live connection…Opening connection… 3s",
  ],
] as const)(
  "shows the %s stage and time in the task bar, keeping the time out of its title",
  (name, title, text) => {
    void act(() => {
      render(
        <ConnectionWaitTitle
          wait={{ stage: name, since: performance.now() }}
        />,
        root,
      );
    });
    advance(3000);
    const slot = root.querySelector(".task-bar-title")!;
    // Both wordings are present; the stylesheet shows one.
    expect(slot.textContent).toBe(text);
    expect(slot.getAttribute("title")).toBe(title);
    expect(root.querySelector("[role], [aria-live], [aria-label]")).toBeNull();
  },
);

it("adds the delay notice without hiding the stage or announcing the time", () => {
  show({ stage: "delayed", since: performance.now() - 6000 });
  expect(stage()).toBe("Server is up, opening the live connection… 6s");
  expect(root.querySelector(".notice-warning")?.textContent).toBe(
    "CyDo is reachable, but the live connection is taking a long time to open. The network may be slow, or another CyDo tab may be holding up the connection. Closing other CyDo tabs can help.",
  );
  expect(root.querySelector("[role], [aria-live]")).toBeNull();
  show({ stage: "opening", since: performance.now() });
  expect(root.querySelector(".notice-warning")).toBeNull();
});
