import type { TaskListEntry } from "./protocol";
import { taskListEntry } from "./testFixtures/controlMessages";
import { taskStateFromEntry } from "./taskFrames";
import { testTaskCapabilities } from "./testFixtures/taskCapabilities";
import { describe, expect, it, vi } from "vitest";
import { makeTaskState } from "./types";

vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
  vi.stubGlobal("document", { querySelector: () => null });
});
import {
  projectDraftTask,
  taskObservationFromEntry,
  type TaskSnapshotEntry,
} from "./useSessionManager";

describe("taskStateFromEntry draft merge", () => {
  const entry = (draft?: string) =>
    taskListEntry({
      capabilities: testTaskCapabilities,
      tid: 11,
      child_count: 0,
      browse_only: false,
      alive: false,
      resumable: false,
      input_state: "stopped" as const,
      agent_bound: false,
      isProcessing: false,
      ...(draft === undefined ? {} : { draft }),
    });

  it("applies an explicitly present newer draft, including a clear", () => {
    const existing = { ...makeTaskState(11, false), serverDraft: "old draft" };

    expect(
      taskStateFromEntry(entry("new draft"), existing, existing.uuid)
        .serverDraft,
    ).toBe("new draft");
    expect(
      taskStateFromEntry(entry(""), existing, existing.uuid).serverDraft,
    ).toBeUndefined();
  });

  it("preserves a prior draft when a snapshot omits the field", () => {
    const existing = { ...makeTaskState(11, false), serverDraft: "old draft" };

    const { draft: _draft, ...snapshot } = entry();
    expect(
      taskStateFromEntry(
        // A legacy snapshot can omit its draft.
        snapshot satisfies Partial<TaskListEntry> as TaskListEntry,
        existing,
        existing.uuid,
      ).serverDraft,
    ).toBe("old draft");
  });
});

describe("taskStateFromEntry usage agent", () => {
  const entry = taskListEntry({
    capabilities: testTaskCapabilities,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    input_state: "stopped" as const,
    agent_bound: false,
    isProcessing: false,
  });

  it("maps the usage agent when seeding a new task from a snapshot", () => {
    expect(
      taskStateFromEntry(
        { ...entry, usage_agent: "work" },
        undefined,
        undefined,
      ).usageAgent,
    ).toBe("work");
  });

  it("maps the snapshot's usage agent to the task", () => {
    const existing = makeTaskState(11, false);
    const agent = "work";

    expect(
      taskStateFromEntry(
        { ...entry, usage_agent: agent },
        existing,
        existing.uuid,
      ).usageAgent,
    ).toBe(agent);
  });

  it.each([null, undefined, ""])(
    "clears a previous usage agent when the snapshot agent is %j",
    (usage_agent) => {
      const existing = {
        ...makeTaskState(11, false),
        usageAgent: "work",
      };

      const { usage_agent: _profile, ...rest } = entry;
      const snapshot =
        usage_agent === undefined ? rest : { ...rest, usage_agent };
      expect(
        taskStateFromEntry(
          // Legacy snapshots can omit the usage agent.
          snapshot satisfies Partial<TaskListEntry> as TaskListEntry,
          existing,
          existing.uuid,
        ).usageAgent,
      ).toBeUndefined();
    },
  );
});

describe("task observation adapter", () => {
  const entry = (fields: Record<string, unknown> = {}) => ({
    capabilities: testTaskCapabilities,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    input_state: "stopped" as const,
    agent_bound: false,
    isProcessing: false,
    ...fields,
  });

  const idleFacts = {
    tid: 11,
    alive: false,
    agentBound: false,
    isProcessing: false,
    hasMessages: false,
  };

  it("drops own-present null and undefined form facts", () => {
    expect(
      taskObservationFromEntry(
        entry({
          draft: null,
          entry_point: undefined,
          agent_name: null,
          status: undefined,
        }),
        false,
      ),
    ).toEqual(idleFacts);
  });

  it("omits absent form facts", () => {
    expect(taskObservationFromEntry(entry(), false)).toEqual(idleFacts);
  });

  it("preserves explicitly empty form strings", () => {
    expect(
      taskObservationFromEntry(
        entry({
          draft: "",
          entry_point: "",
          agent_name: "",
          status: "pending",
        }),
        false,
      ),
    ).toEqual({
      ...idleFacts,
      entryPoint: "",
      agent: "",
      status: "pending",
    });
  });
});

describe("task observation activity facts", () => {
  it("preserves an alive failed task with messages and no processing", () => {
    expect(
      taskObservationFromEntry(
        {
          tid: 11,
          alive: true,
          agent_bound: true,
          isProcessing: false,
          status: "failed",
        },
        true,
      ),
    ).toEqual({
      tid: 11,
      alive: true,
      agentBound: true,
      isProcessing: false,
      status: "failed",
      hasMessages: true,
    });
  });
});

describe("draft projection validation", () => {
  const form = {
    text: "new text",
    title: "",
    overrides: {},
    entryPoint: "entry",
    agent: "agent",
  };
  const task = {
    ...makeTaskState(71, false),
    projectPath: "/project",
    taskType: "snapshot-type",
    entryPoint: "entry",
  };

  const projected = { ...task, title: form.text, agentName: form.agent };
  it("reuses the task when the draft projection is already applied", () => {
    expect(projectDraftTask(projected, 71, form, form.text)).toBe(projected);
  });

  it.each(["title", "entryPoint", "agentName"] as const)(
    "replaces the task when the projected %s changes",
    (field) => {
      const previous = Object.freeze({ ...projected, [field]: "old value" });
      const next = projectDraftTask(previous, 71, form, form.text);
      expect(next).not.toBe(previous);
      expect(next).toEqual(projected);
    },
  );

  it("projects an unresolved agent without changing the underlying task agent", () => {
    expect(
      projectDraftTask(
        {
          ...task,
          agentName: "snapshot-agent",
          serverDraft: "server observation",
        },
        71,
        { ...form, agent: null },
        form.text,
      ),
    ).toMatchObject({
      agentName: "snapshot-agent",
      title: form.text,
      serverDraft: "server observation",
    });
  });

  it("requires the underlying task", () => {
    expect(() => projectDraftTask(undefined, 71, form, form.text)).toThrow(
      "Draft projection requires task 71",
    );
  });

  it("keeps the saved task type while projecting a different entry", () => {
    expect(
      projectDraftTask(task, 71, { ...form, entryPoint: "other" }, form.text),
    ).toMatchObject({
      taskType: "snapshot-type",
      entryPoint: "other",
    });
  });
});

describe("taskStateFromEntry creator", () => {
  const entry: TaskSnapshotEntry = taskListEntry({
    capabilities: testTaskCapabilities,
    tid: 11,
    alive: false,
    resumable: false,
    input_state: "stopped" as const,
    agent_bound: false,
    isProcessing: false,
    child_count: 0,
    browse_only: false,
  });

  it("maps the creator on new snapshots and later updates", () => {
    const uncreated = taskStateFromEntry(entry, undefined, undefined);
    expect(uncreated.creatorTid).toBeUndefined();
    const snapshot = { ...entry, creator_tid: 7 };
    expect(taskStateFromEntry(snapshot, undefined, undefined).creatorTid).toBe(
      7,
    );
    const updated = taskStateFromEntry(snapshot, uncreated, uncreated.uuid);
    expect(updated.creatorTid).toBe(7);
    expect(taskStateFromEntry(entry, updated, updated.uuid).creatorTid).toBe(7);
  });
});
