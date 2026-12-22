import assert from "node:assert/strict";
import { taskView } from "../../web/src/headless/render";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";

// Exercises Copilot's native abort and unfinished-tool run closure.
harnessTest(
  "interrupted tool settles with an error live and on replay",
  {
    only: ["copilot"],
    because: "Checks Copilot's native abort and run closure.",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "copilot-tool-replay");
    const { command } = gate;
    const tid = await client.createTask(agentType, gate.prompt);
    const tool = (await taskView(client, tid)).locator(".tool-call", {
      hasText: command,
    });
    const running = tool.locator(".tool-icon-spinner title", {
      hasText: "Running",
    });
    await client.waitFor(
      "Bash starts running",
      async () => (await running.count()) === 1
    );
    await gate.waitForStart(client);
    const started = await client.waitForOne("Bash item start", () =>
      client.frames.flatMap((frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "item/started" &&
        frame.event.item_type === "tool_use" &&
        frame.event.name === "Bash"
          ? [frame.event]
          : []
      )
    );
    const toolEvents = (from: number) =>
      client.frames
        .slice(from)
        .flatMap((frame) =>
          "event" in frame &&
          frame.tid === tid &&
          (frame.event.type === "item/completed" ||
            frame.event.type === "item/result") &&
          frame.event.item_id === started.item_id
            ? [frame.event]
            : []
        );

    const assertToolEvents = (
      phase: string,
      events: ReturnType<typeof toolEvents>
    ) => {
      assert.deepEqual(
        events.map(({ type, is_error }) => ({ type, is_error })),
        [
          { type: "item/completed", is_error: true },
          { type: "item/result", is_error: true },
        ],
        `${phase} emits an error completion followed by an error result`
      );
    };
    const errorTool = (await taskView(client, tid)).locator(".tool-call.tool-error", {
      hasText: command,
    });
    const readToolState = async () => ({
      toolRows: await tool.count(),
      runningSpinners: await running.count(),
      errorRows: await errorTool.count(),
    });

    const liveFrom = client.frames.length;
    client.interrupt(tid);
    await client.waitForTurnIdle(tid, () =>
      client.frames
        .slice(liveFrom)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            frame.event.end_reason === "interrupted"
        )
    );
    const live = await readToolState();
    const liveEvents = toolEvents(liveFrom);

    await endTask(client, tid);
    await client.waitForHistory();
    const replayFrom = client.frames.length;
    await client.reloadHistory(tid);
    const replay = await readToolState();

    const settled = { toolRows: 1, runningSpinners: 0, errorRows: 1 };
    assert.deepEqual(
      { live, replay },
      { live: settled, replay: settled },
      "Bash appears once as a terminal error both live and after cold replay"
    );
    assertToolEvents("Live interruption", liveEvents);
    assertToolEvents("Cold replay", toolEvents(replayFrom));
  }
);
