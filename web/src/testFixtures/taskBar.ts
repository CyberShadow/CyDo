import { taskBarInputs, type TaskBarInputs } from "../taskBarSlots";
import { makeTaskState } from "../types";
import { testTaskActionRefusals } from "./taskActionRefusals";

export function taskBarFixture(
  overrides: Partial<TaskBarInputs> = {},
): TaskBarInputs {
  return {
    ...taskBarInputs({
      ...makeTaskState(1),
      actionRefusals: testTaskActionRefusals,
    }),
    historyLoaded: true,
    ...overrides,
  };
}
