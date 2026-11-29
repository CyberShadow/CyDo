import type { TaskCapabilities } from "../protocol";

export const testTaskCapabilities: TaskCapabilities = {
  send: true,
  interrupt: true,
  stop: true,
  resume: true,
  fork: true,
  undo: true,
  edit_message: true,
  edit_raw_event: true,
  unsend: true,
  draft: true,
  configure: true,
  respond: true,
  approve_retry: true,
  manage: true,
  promote: false,
  ask_target: true,
  file_revert: true,
  background_tool_call: true,
};
