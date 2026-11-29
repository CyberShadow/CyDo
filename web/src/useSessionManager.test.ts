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
  const entry = (draft?: string) => ({
    capabilities: testTaskCapabilities,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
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

    expect(
      taskStateFromEntry(entry(), existing, existing.uuid).serverDraft,
    ).toBe("old draft");
  });
});

describe("taskStateFromEntry usage profile", () => {
  const entry = {
    capabilities: testTaskCapabilities,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
  };

  it("maps the usage profile when seeding a new task from a snapshot", () => {
    expect(
      taskStateFromEntry(
        { ...entry, usage_profile: "/profiles/work" },
        undefined,
        undefined,
      ).usageProfile,
    ).toBe("/profiles/work");
  });

  it("maps the snapshot's usage profile to the task", () => {
    const existing = makeTaskState(11, false);
    const profile = "/profiles/work";

    expect(
      taskStateFromEntry(
        { ...entry, usage_profile: profile },
        existing,
        existing.uuid,
      ).usageProfile,
    ).toBe(profile);
  });

  it.each([null, undefined, ""])(
    "clears a previous usage profile when the snapshot profile is %j",
    (usage_profile) => {
      const existing = {
        ...makeTaskState(11, false),
        usageProfile: "/profiles/work",
      };

      expect(
        taskStateFromEntry({ ...entry, usage_profile }, existing, existing.uuid)
          .usageProfile,
      ).toBeUndefined();
    },
  );
});

describe("task observation adapter", () => {
  const entry = (fields: Record<string, unknown> = {}) =>
    ({
      capabilities: testTaskCapabilities,
      tid: 11,
      child_count: 0,
      browse_only: false,
      alive: false,
      resumable: false,
      agent_bound: false,
      isProcessing: false,
      ...fields,
    }) as TaskSnapshotEntry;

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
      text: "",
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
          capabilities: testTaskCapabilities,
          tid: 11,
          child_count: 0,
          browse_only: false,
          alive: true,
          resumable: false,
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
    expect(projectDraftTask(projected, 71, form)).toBe(projected);
  });

  it.each(["title", "entryPoint", "agentName"] as const)(
    "replaces the task when the projected %s changes",
    (field) => {
      const previous = Object.freeze({ ...projected, [field]: "old value" });
      const next = projectDraftTask(previous, 71, form);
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
      ),
    ).toMatchObject({
      agentName: "snapshot-agent",
      title: form.text,
      serverDraft: "server observation",
    });
  });

  it("requires the underlying task", () => {
    expect(() => projectDraftTask(undefined, 71, form)).toThrow(
      "Draft projection requires task 71",
    );
  });

  it("keeps the saved task type while projecting a different entry", () => {
    expect(
      projectDraftTask(task, 71, { ...form, entryPoint: "other" }),
    ).toMatchObject({
      taskType: "snapshot-type",
      entryPoint: "other",
    });
  });
});

describe("taskStateFromEntry creator", () => {
  const entry: TaskSnapshotEntry = {
    capabilities: testTaskCapabilities,
    tid: 11,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
    child_count: 0,
    browse_only: false,
  };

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
