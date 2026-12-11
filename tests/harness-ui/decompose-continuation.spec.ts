import type { TaskCreatedMessage, TaskReloadMessage } from "../../web/src/protocol";
import { test, expect, enterSession, sendMessage, responseTimeout } from "./fixtures";

// Codex only: exercises the Codex developer-prompt fallback on resumed
// context (96f53c92).
test("triage -> decompose keep_context uses strengthened resumed handoff", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  const taskCreatedEvents: Array<Pick<TaskCreatedMessage, "tid" | "parent_tid"> & Partial<Pick<TaskCreatedMessage, "relation_type">>> = [];
  const taskReloadEvents: Array<Pick<TaskReloadMessage, "tid"> & Partial<Pick<TaskReloadMessage, "reason">>> = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (event) => {
      try {
        const data = JSON.parse(event.payload.toString());
        if (data.type === "task_created") {
          taskCreatedEvents.push({
            tid: data.tid,
            parent_tid: data.parent_tid,
            relation_type: data.relation_type,
          });
        } else if (data.type === "task_reload") {
          taskReloadEvents.push({
            tid: data.tid,
            reason: data.reason,
          });
        }
      } catch { /* ignore non-JSON frames */ }
    });
  });

  await enterSession(page);

  await sendMessage(page, "call task triage call switchmode decompose");

  await expect(async () => {
    const triageChild = taskCreatedEvents.find((e) => e.relation_type === "subtask");
    expect(triageChild).toBeTruthy();
  }).toPass({ timeout: responseTimeout(agentType) });
  const triageTid = taskCreatedEvents.find((e) => e.relation_type === "subtask")!.tid;

  await expect(async () => {
    const continuationReload = taskReloadEvents.find(
      (e) => e.tid === triageTid && e.reason === "continuation",
    );
    expect(continuationReload).toBeTruthy();
  }).toPass({ timeout: responseTimeout(agentType) });

  await expect(async () => {
    const createdAfterSwitch = taskCreatedEvents
      .find((e) => e.relation_type === "subtask" && e.parent_tid === triageTid);
    expect(createdAfterSwitch).toBeTruthy();
  }).toPass({ timeout: responseTimeout(agentType) });
});
