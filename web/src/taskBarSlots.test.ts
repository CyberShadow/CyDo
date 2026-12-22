import { expect, it } from "vitest";
import {
  endResumeSlot,
  interruptControl,
  killArchiveSlot,
  pauseSlot,
  taskBarInputs,
  type BarPane,
  type TaskBarInputs,
} from "./taskBarSlots";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import { taskBarFixture } from "./testFixtures/taskBar";
import { makeTaskState } from "./types";

const unsupported = "This agent does not support ending sessions";
const refused = "Task is paused";
const pause = (enabled: boolean, reason?: string) =>
  ({ kind: "pause", enabled, reason }) as const;
const unpause = (enabled: boolean) => ({ kind: "unpause", enabled }) as const;
const end = (enabled: boolean, pressed = false, reason?: string) =>
  ({ kind: "end", enabled, pressed, reason }) as const;
const resume = (enabled: boolean, reason?: string) =>
  ({ kind: "resume", enabled, reason }) as const;
const archive = (enabled: boolean, reason?: string) =>
  ({ kind: "archive", enabled, reason }) as const;
const kill = { kind: "kill" } as const;

const cases = [
  [
    "paused sleeping",
    { paused: true, sleeping: true },
    "task",
    0,
    unpause(true),
    end(true),
    archive(true),
  ],
  [
    "paused waiting",
    { paused: true, alive: true },
    "task",
    0,
    unpause(true),
    end(true),
    archive(false),
  ],
  [
    "paused without Stop",
    { paused: true, alive: true, stopRefusal: unsupported },
    "task",
    0,
    unpause(true),
    end(false, false, unsupported),
    archive(false),
  ],
  [
    "running without Stop",
    { alive: true, stopRefusal: unsupported },
    "task",
    0,
    pause(true),
    end(false, false, unsupported),
    archive(false),
  ],
  [
    "ending",
    { ending: true, stopRefusal: "The session is already ending" },
    "task",
    0,
    pause(true),
    end(false, true, "The session is already ending"),
    archive(true),
  ],
  [
    "end requested",
    { alive: true, endRequested: true, canKill: true },
    "task",
    0,
    pause(true),
    end(true, true),
    kill,
  ],
  ["loaded history", {}, "task", 0, pause(true), resume(true), archive(true)],
  [
    "unloaded history",
    { historyLoaded: false },
    "task",
    0,
    pause(true),
    resume(false),
    archive(false),
  ],
  [
    "unloaded draft history",
    { historyLoaded: false },
    "draft",
    0,
    pause(false),
    resume(false),
    archive(true),
  ],
  [
    "live paused draft",
    { alive: true, paused: true },
    "draft",
    0,
    unpause(false),
    resume(false),
    archive(false),
  ],
  ["killable task descendant", {}, "task", 1, pause(true), resume(true), kill],
  [
    "killable draft descendant",
    {},
    "draft",
    1,
    pause(false),
    resume(false),
    kill,
  ],
  [
    "refused actions",
    { pauseRefusal: refused, resumeRefusal: refused, archiveRefusal: refused },
    "task",
    0,
    pause(false, refused),
    resume(false, refused),
    archive(false, refused),
  ],
] satisfies Array<
  [
    string,
    Partial<TaskBarInputs>,
    BarPane,
    number,
    ReturnType<typeof pauseSlot>,
    ReturnType<typeof endResumeSlot>,
    ReturnType<typeof killArchiveSlot>,
  ]
>;

it.each(cases)(
  "%s selects the expected task bar slots",
  (
    _,
    overrides,
    pane,
    subtree,
    expectedPause,
    expectedEndResume,
    expectedKillArchive,
  ) => {
    const inputs = taskBarFixture(overrides);
    expect(pauseSlot(inputs, pane)).toStrictEqual(expectedPause);
    expect(endResumeSlot(inputs, pane)).toStrictEqual(expectedEndResume);
    expect(killArchiveSlot(inputs, pane, subtree)).toStrictEqual(
      expectedKillArchive,
    );
  },
);

it.each([
  ["idle", "waiting", null],
  ["detached", "completed", "The owning session is not tracking this task"],
] as const)(
  "keeps End in the lifecycle slot for a Copilot subagent (%s)",
  (_, status, stopRefusal) => {
    const task = makeTaskState(2);
    task.resourceKind = "copilot_subagent";
    task.status = status;
    task.historyLoaded = true;
    task.actionRefusals = { ...testTaskActionRefusals, stop: stopRefusal };

    expect(endResumeSlot(taskBarInputs(task), "task")).toStrictEqual(
      end(stopRefusal === null, false, stopRefusal ?? undefined),
    );
  },
);

it.each([
  [false, refused, { shown: false }],
  [true, undefined, { shown: true, enabled: true, reason: undefined }],
  [true, refused, { shown: true, enabled: false, reason: refused }],
] as const)(
  "decides Interrupt with processing=%s and refusal=%s",
  (isProcessing, interruptRefusal, expected) => {
    expect(
      interruptControl({
        hasActionRefusals: true,
        isProcessing,
        interruptRefusal,
      }),
    ).toStrictEqual(expected);
  },
);
