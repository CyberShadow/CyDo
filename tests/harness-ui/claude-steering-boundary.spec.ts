import { readCompleteJsonLines } from "../../web/src/test-support/appendLogs";
import { blockedCommand } from "../lib/blocked-command";
import { liveEventPatches } from "../lib/history-wire";
import {
  test,
  expect,
  enterSession,
  openUndoMenu,
  chooseUndo,
  sendMessage,
  steerMessage,
  endSession,
  killSession,
  responseTimeout,
  assistantText,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";
import { existsSync, mkdtempSync, readdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const captureDir = mkdtempSync(join(tmpdir(), "cydo-claude-steering-capture-"));
test.use({
  backendEnv: {
    CYDO_REAL_CLAUDE_BIN: process.env.CYDO_CLAUDE_BIN ?? "claude",
    CYDO_CLAUDE_BIN: join(__dirname, "..", "claude-capture-wrapper.sh"),
    CYDO_CAPTURE_DIR: captureDir,
  },
});

function lines(path: string): string[] {
  try {
    return readHistoryFile(path).split("\n").filter(Boolean);
  } catch {
    return [];
  }
}

function captureRecords(stream: "stdin" | "stdout", finished = false): any[] {
  return readdirSync(captureDir)
    .sort()
    .flatMap((pid) => {
      const path = join(captureDir, pid, stream + ".ndjson");
      // Check the final tail after both tee writers have finished.
      if (finished) {
        const bytes = readFileSync(path);
        if (bytes.length && bytes.at(-1) !== 0x0a)
          throw new Error(`Unterminated capture record in ${path}`);
      }
      return readCompleteJsonLines(path).map((record, index) => {
        if (!record || typeof record !== "object" || Array.isArray(record))
          throw new Error(
            `Expected JSON object in ${path} at line ${index + 1}`,
          );
        return record;
      });
    });
}

function queuedUser(page: import("@playwright/test").Page, text: string) {
  return page
    .locator(".message-wrapper:visible", {
      has: page.locator(".message.user-message:visible:not(.meta-message)", {
        hasText: text,
      }),
    })
    .last();
}

function eventHasText(event: any, text: string) {
  return (
    (typeof event?.text === "string" && event.text.includes(text)) ||
    (Array.isArray(event?.content) &&
      event.content.some(
        (block: any) =>
          block?.type === "text" &&
          typeof block.text === "string" &&
          block.text.includes(text),
      ))
  );
}

// Claude-only: captures the Claude CLI's stdin (CYDO_CLAUDE_BIN wrapper) and
// its queue-operation records.
test(
  "Claude queue boundaries withhold live actions and retain offline undo",
  { tag: "@claude-only" },
  async ({ page, agentType, backend }) => {
    const marker = "PROVISIONAL_QUEUE_BOUNDARY";
    const prompt = `Please reply with "${marker}"`;
    const frames: any[] = [];
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {}
      });
    });
    await enterSession(page);
    await sendMessage(page, 'Please reply with "steering-baseline"');
    await expect(assistantText(page, "steering-baseline")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect
      .poll(
        () =>
          captureRecords("stdin").filter((line) => line.type === "user").length,
      )
      .toBeGreaterThan(0);
    const baselineInput = captureRecords("stdin").find(
      (line) => line.type === "user",
    );
    expect(baselineInput?.uuid).toBeTruthy();
    const tid = currentTaskTid(page);
    const historyPath = historyPathForTask(tid);
    await expect
      .poll(
        () =>
          captureRecords("stdout").filter(
            (line) =>
              line.type === "user" &&
              line.isReplay &&
              line.uuid === baselineInput.uuid,
          ).length,
      )
      .toBe(1);
    await expect
      .poll(
        () =>
          lines(historyPath)
            .map((line) => JSON.parse(line))
            .filter(
              (line) =>
                line.type === "user" && line.uuid === baselineInput.uuid,
            ).length,
      )
      .toBe(1);
    await expect(() => {
      const baselineFrames = liveEventPatches(frames).filter(
        ({ patch, target }) =>
          target?.event?.type === "item/started" &&
          target?.event?.item_type === "user_message" &&
          !target?.event?.pending &&
          !target?.event?.is_meta &&
          eventHasText(
            target?.event,
            'Please reply with "steering-baseline"',
          ) &&
          patch.event.boundary?.kind === "user" &&
          patch.event.boundary?.anchor === baselineInput.uuid,
      );
      expect(baselineFrames).toHaveLength(1);
    }).toPass({ timeout: responseTimeout(agentType) });

    await killSession(page, agentType);
    await page.locator(".btn-banner-resume").click();
    await expect(page.locator(".btn-banner-stop")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await sendMessage(page, 'Please reply with "steering-resumed"');
    await expect(assistantText(page, "steering-resumed")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    const resumedInput = captureRecords("stdin").find(
      (line) =>
        line.type === "user" &&
        line.message?.content === 'Please reply with "steering-resumed"',
    );
    expect(resumedInput?.uuid).toBeTruthy();
    expect(resumedInput.uuid).not.toBe(baselineInput.uuid);
    await expect
      .poll(
        () =>
          captureRecords("stdout").filter(
            (line) =>
              line.type === "user" &&
              line.isReplay &&
              line.uuid === resumedInput.uuid,
          ).length,
      )
      .toBe(1);
    await expect
      .poll(
        () =>
          lines(historyPath)
            .map(JSON.parse)
            .filter(
              (line) => line.type === "user" && line.uuid === resumedInput.uuid,
            ).length,
      )
      .toBe(1);
    await expect(() => {
      const resumedFrames = liveEventPatches(frames).filter(
        ({ patch, target }) =>
          target?.event?.type === "item/started" &&
          target?.event?.item_type === "user_message" &&
          !target?.event?.pending &&
          !target?.event?.is_meta &&
          eventHasText(target?.event, 'Please reply with "steering-resumed"') &&
          patch.event.boundary?.kind === "user" &&
          patch.event.boundary?.anchor === resumedInput.uuid,
      );
      expect(resumedFrames).toHaveLength(1);
    }).toPass({ timeout: responseTimeout(agentType) });
    await expect
      .poll(
        () =>
          lines(historyPath)
            .map((line) => JSON.parse(line))
            .filter(
              (line) =>
                line.type === "user" && line.uuid === baselineInput.uuid,
            ).length,
      )
      .toBe(1);

    const gate = blockedCommand(
      "/tmp/cydo-test-workspace",
      "steering-boundary",
      "sleep 5",
    );
    let busyFrameStart: number;
    try {
      await sendMessage(page, gate.prompt);
      await expect(
        page.locator(".tool-call", { hasText: "sleep 5" }),
      ).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      await expect.poll(() => existsSync(gate.started)).toBe(true);
      busyFrameStart = frames.length;
      await steerMessage(page, prompt);
      await expect
        .poll(() =>
          lines(historyPath).some(
            (line) =>
              line.includes('"operation":"enqueue"') && line.includes(marker),
          ),
        )
        .toBe(true);
    } finally {
      gate.release();
    }

    await expect
      .poll(() =>
        lines(historyPath).some(
          (line) =>
            line.includes('"type":"attachment"') &&
            line.includes('"source_uuid"'),
        ),
      )
      .toBe(true);
    const capturedInputs = captureRecords("stdin").filter(
      (line) => line.type === "user",
    );
    const queuedInput = capturedInputs.at(-1);
    expect(queuedInput?.uuid).toBeTruthy();
    expect(queuedInput.uuid).not.toBe(baselineInput.uuid);
    expect(
      lines(historyPath).some(
        (line) =>
          line.includes('"source_uuid"') && line.includes(queuedInput.uuid),
      ),
    ).toBe(true);
    await expect
      .poll(() =>
        captureRecords("stdout").some(
          (line) =>
            line.type === "user" &&
            line.isReplay &&
            line.uuid === queuedInput?.uuid,
        ),
      )
      .toBe(true);
    expect(
      lines(historyPath)
        .map((line) => JSON.parse(line))
        .filter(
          (line) => line.type === "user" && line.uuid === queuedInput?.uuid,
        ),
    ).toHaveLength(0);
    await expect
      .poll(() =>
        lines(historyPath).some((line) => {
          const record = JSON.parse(line);
          return (
            record.type === "queue-operation" && record.operation === "remove"
          );
        }),
      )
      .toBe(true);
    const remove = lines(historyPath)
      .map((line) => JSON.parse(line))
      .find(
        (line) =>
          line.type === "queue-operation" && line.operation === "remove",
      );
    expect(remove.uuid).toBeFalsy();
    expect(remove.native_uuid).toBeFalsy();
    expect(remove.correlation_id).toBeFalsy();
    // The absorbed message is steering, not a removed one: the live queue
    // lifecycle comes from stdout, and the tail confirms nothing.
    expect(
      frames.some(
        (frame) =>
          frame?.event?.type === "user_message/consumed" &&
          frame.event.consumed_as === "removed",
      ),
    ).toBe(false);
    await expect
      .poll(() =>
        frames
          .slice(busyFrameStart)
          .some((frame) => frame?.event?.type === "turn/stop"),
      )
      .toBe(true);
    expect(
      liveEventPatches(frames).filter(
        ({ patch, target }) =>
          target?.event?.type === "item/started" &&
          target?.event?.item_type === "user_message" &&
          eventHasText(target?.event, prompt) &&
          patch.event.boundary,
      ),
    ).toHaveLength(0);

    const live = queuedUser(page, marker);
    await expect(live).toBeVisible({ timeout: responseTimeout(agentType) });
    await expect(live.locator(".steering-message")).toBeVisible();
    await live.hover();
    await expect(live.locator(".fork-btn, .undo-btn")).toHaveCount(0);
    await expect(page.locator(".command-error-dialog")).toHaveCount(0);

    await endSession(page);
    await page.reload();
    const offline = queuedUser(page, marker);
    await expect(offline).toBeVisible({ timeout: responseTimeout(agentType) });
    // Reloaded from the session file, the absorbed message is still steering.
    await expect(offline.locator(".steering-message")).toBeVisible();
    await expect(offline.locator(".removed-message")).toHaveCount(0);
    await offline.hover();
    await expect(offline.locator(".undo-btn")).toBeVisible();
    await expect(offline.locator(".undo-btn")).not.toHaveAttribute(
      "title",
      /file checkpoint available/,
    );
    await expect(offline.locator(".fork-btn")).toHaveCount(0);
    const menu = await openUndoMenu(offline);
    await expect(menu.getByRole("menuitem")).toHaveCount(1);
    await chooseUndo(page, "Undo conversation");
    await expect(assistantText(page, "steering-baseline")).toBeVisible();
    await expect(assistantText(page, "steering-resumed")).toBeVisible();
    await expect
      .poll(
        () =>
          lines(historyPath)
            .map(JSON.parse)
            .filter(
              (line) =>
                line.type === "user" &&
                (line.uuid === baselineInput.uuid ||
                  line.uuid === resumedInput.uuid),
            ).length,
      )
      .toBe(2);
    await expect(queuedUser(page, marker)).toHaveCount(0);
    await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
      prompt,
    );
    expect(lines(historyPath).some((line) => line.includes(marker))).toBe(
      false,
    );
    await backend.stop();
    const processes = readdirSync(captureDir);
    await expect.poll(() =>
      processes.every((pid) =>
        ["stdin", "stdout"].every((stream) =>
          existsSync(join(captureDir, pid, stream + ".done")),
        ),
      ),
    ).toBe(true);
    captureRecords("stdin", true);
    captureRecords("stdout", true);
  },
);
