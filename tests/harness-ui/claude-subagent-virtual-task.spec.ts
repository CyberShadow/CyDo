import type {
  AgnosticEvent,
  TaskDiagnosticEvent,
  TaskEventEnvelope,
  TaskStartedEvent,
  TaskUpdatedEvent,
  TurnResultEvent,
} from "../../web/src/protocol";
import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  currentTaskTid,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  taskPane,
  test,
} from "./fixtures";

function subagentGate(workspace: string) {
  const path = join(workspace, `subagent-${randomUUID()}.release`);
  const prompt = `run command until test -f '${path}'; do sleep 0.1; done && echo hello`;
  return { path, prompt };
}

// Claude-only: runs Claude's native nested Agent and SendMessage tools and
// replays their subagent transcripts.
test(
  "a nested Claude subagent retains its read-only task through native revival and restart",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const observed: Array<Pick<TaskEventEnvelope, "tid"> & {
      event: Pick<AgnosticEvent, "type"> & Partial<Pick<TaskStartedEvent, "description" | "task_id">> & Pick<TaskUpdatedEvent, "status"> & Partial<Pick<TaskDiagnosticEvent, "severity" | "subject" | "body">>;
    }> = [];
    page.on("websocket", (socket) => {
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.event) observed.push(frame);
      });
    });
    const gate = subagentGate(backend.wsDir);
    try {
      await enterSession(page);
      await page.locator("button.task-type-row", { hasText: "blank" }).click();

      const timeout = responseTimeout(agentType);
      const childRow = page.locator(".sidebar-item", {
        hasText: "test subtask",
      });
      await sendMessage(page, `spawn task spawn task ${gate.prompt}`);
      const ownerTid = currentTaskTid(page);
      await expect(childRow.locator(".processing")).toBeVisible({ timeout });
      await expect(childRow).not.toHaveClass(/top-level/);
      await childRow.click();

      const childTid = currentTaskTid(page);
      const child = taskPane(page, childTid);
      const bash = child.locator(".tool-call").filter({
        has: page.locator(".tool-name", { hasText: "Bash" }),
      });
      await expect(child.getByText(gate.prompt, { exact: true })).toBeVisible({
        timeout,
      });
      await expect(bash).toBeVisible({ timeout });
      writeFileSync(gate.path, "");

      async function expectChildHistory() {
        await expect(child.getByText(gate.prompt, { exact: true })).toBeVisible(
          { timeout },
        );
        await expect(bash).toBeVisible();
        await expect(child.getByText("Done.", { exact: true })).toBeVisible({
          timeout,
        });
        const output = bash.locator(".tool-result-container");
        if (!(await output.isVisible()))
          await bash.locator(".tool-result-header").click();
        await expect(output.getByText("hello", { exact: true })).toBeVisible();
        await expect(
          child.locator(".input-textarea, .undo-btn, .fork-btn"),
        ).toHaveCount(0);
      }
      await expectChildHistory();

      const ownerEvents = (type: string) =>
        observed
          .filter(
            (frame) => frame.tid === ownerTid && frame.event.type === type,
          )
          .map((frame) => frame.event);
      await expect
        .poll(() => ownerEvents("turn/result").length, { timeout })
        .toBeGreaterThan(0);
      const childId = ownerEvents("task/started").find(
        (event) => event.description === "test subtask",
      )?.task_id;
      expect(childId).toBeTruthy();
      await child.getByTestId("resource-owner-link").click();
      const beforeSearch = ownerEvents("turn/result").length;
      await sendMessage(page, "load send tool");
      await expect
        .poll(() => ownerEvents("turn/result").length, { timeout })
        .toBeGreaterThan(beforeSearch);
      await sendMessage(page, `send to ${childId}`);
      await expect
        .poll(
          () =>
            ownerEvents("task/started").filter(
              (event) => event.task_id === childId,
            ).length,
          { timeout },
        )
        .toBe(2);
      await expect(childRow).toHaveCount(1);
      await childRow.click();
      expect(currentTaskTid(page)).toBe(childTid);
      const revived = child.locator('[data-testid="assistant-text"]', {
        hasText: "REVIVED_CHILD_MARKER",
      });
      await expect(revived).toBeVisible({ timeout });
      await expect
        .poll(
          () =>
            ownerEvents("task/notification").filter(
              (event) =>
                event.task_id === childId && event.status === "completed",
            ).length,
          { timeout },
        )
        .toBe(2);

      async function openChildFromOwner() {
        await child.getByTestId("resource-owner-link").click();
        const parentChip = taskPane(page, ownerTid).getByTestId(
          "claude-subagent-open",
        );
        await expect(parentChip).toBeVisible({ timeout });
        expect(
          ownerEvents("cydo/task_diagnostic").filter(
            (event) =>
              event.severity === "error" && event.subject === "CyDo error",
          ),
        ).toEqual([]);
        await parentChip.click();
        const childChip = taskPane(page, currentTaskTid(page)).getByTestId(
          "claude-subagent-open",
        );
        await expect(childChip).toBeVisible({ timeout });
        await childChip.click();
        expect(currentTaskTid(page)).toBe(childTid);
      }
      await openChildFromOwner();

      await backend.restart();
      await page.reload();
      await expect(childRow).toBeVisible({ timeout });
      await expectChildHistory();
      await expect(revived).toBeVisible({ timeout });
      await openChildFromOwner();
    } finally {
      rmSync(gate.path, { force: true });
    }
  },
);

// Claude-only: stops a native Claude subagent through the CLI's stop_task
// control request.
test(
  "interrupting a Claude subagent ends its run and lets its owner finish",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const observed: Array<Pick<TaskEventEnvelope, "tid"> & {
      event: Pick<AgnosticEvent, "type"> & Partial<Pick<TaskUpdatedEvent, "task_id" | "status"> & Pick<TurnResultEvent, "subtype">>;
    }> = [];
    page.on("websocket", (socket) => {
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.event) observed.push(frame);
      });
    });
    const gate = subagentGate(backend.wsDir);
    try {
      await enterSession(page);
      await page.locator("button.task-type-row", { hasText: "blank" }).click();
      await sendMessage(page, `spawn task ${gate.prompt}`);
      const owner = currentTaskTid(page);
      const timeout = responseTimeout(agentType);
      const childRow = page.locator(".sidebar-item", {
        hasText: "test subtask",
      });
      await expect(childRow.locator(".processing")).toBeVisible({ timeout });
      await childRow.click();
      const child = taskPane(page, currentTaskTid(page));
      await expect(child.getByText(gate.prompt, { exact: true })).toBeVisible({
        timeout,
      });
      await expect(
        child.locator(".tool-name", { hasText: "Bash" }),
      ).toBeVisible({ timeout });
      const startedAgentId = () =>
        observed.find(
          (frame) => frame.tid === owner && frame.event.type === "task/started",
        )?.event.task_id;
      await expect.poll(startedAgentId, { timeout }).toBeDefined();
      const agentId = startedAgentId();

      const first = observed.length;
      const interrupt = child.getByRole("button", {
        name: "Interrupt",
        exact: true,
      });
      await interrupt.click();
      await expect
        .poll(
          () =>
            observed
              .slice(first)
              .find(
                (frame) =>
                  frame.tid === owner &&
                  frame.event.type === "task/notification" &&
                  frame.event.task_id === agentId,
              )?.event.status,
          { timeout },
        )
        .toMatch(/^(stopped|killed|failed)$/);
      await expect(interrupt).toHaveCount(0);
      await expect
        .poll(
          () =>
            observed
              .slice(first)
              .some(
                (frame) =>
                  frame.tid === owner &&
                  frame.event.type === "turn/result" &&
                  frame.event.subtype === "success",
              ),
          { timeout },
        )
        .toBe(true);
    } finally {
      writeFileSync(gate.path, "");
    }
  },
);
