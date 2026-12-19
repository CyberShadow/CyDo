import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import {
  existsSync,
  lstatSync,
  readdirSync,
  readFileSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { readBackendLog } from "../lib/backend";
import { blockedCommand } from "../lib/blocked-command";
import {
  assertFirstPrompt,
  assertNoRequestBeforePrompt,
  belongsToGeminiConversation,
  originalGeminiPrompt,
  readGeminiRequests,
} from "../lib/gemini-capture";
import { harnessTest } from "../lib/harness";
import { lookupTaskSession } from "../lib/history";
import { endTask, killTask } from "../lib/session-lifecycle";

function waitForRunningCommand(client: HarnessClient, tid: number) {
  // The intermediate turn/stop of a backgrounded command's async-output pass
  // marks the block completed, so the absence of a result shows it is still running.
  return client.waitFor(`task ${tid} starts its command`, () =>
    client
      .toolBlocks(tid, "agy/run_command")
      .find((block) => block.result === undefined),
  );
}

function waitForReply(client: HarnessClient, tid: number, reply: string) {
  return client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

function waitForAsyncToolOutput(
  client: HarnessClient,
  label: string,
  original: string,
  fromOffset: number,
) {
  return client.waitFor(label, () =>
    readGeminiRequests()
      .slice(fromOffset)
      .some(
        (request) =>
          request.isToolOutput &&
          belongsToGeminiConversation(request, original),
      ),
  );
}

// Checks Antigravity's recovery after a backend crash.
harnessTest(
  "crashed task waits for the restart nudge before making a model request",
  { only: ["agy"], because: "Checks Antigravity's recovery after a backend crash" },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "agy-crash");
    const tid = await client.createTask(agentType, gate.prompt);
    await waitForRunningCommand(client, tid);
    await gate.waitForStart(client);
    const { original } = originalGeminiPrompt(gate.prompt);

    client.disconnect();
    await backend.crash();
    const restartOffset = readGeminiRequests().length;
    await backend.start();
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();

    await waitForReply(client, tid, "Done.");
    assertNoRequestBeforePrompt(original, restartOffset, "Restart nudge");
    const [command] = client.toolBlocks(tid, "agy/run_command");
    assert.ok(command?.completed, "recovered command should be finished");
    assert.equal(
      command.result?.isError,
      true,
      "recovered command should have failed",
    );
  },
);

const stopLog = "/tmp/cydo-agy-stop.log";

// A native Antigravity command keeps the prompt in flight until it is stopped.
harnessTest(
  "Stop cancels a running agy tool and leaves the task idle",
  {
    only: ["agy"],
    because: "Checks Antigravity ACP cancel during a native command",
    backendLogPath: stopLog,
  },
  async ({ client, agentType, backend }) => {
    const started = join(backend.wsDir, `agy-stop-${randomUUID()}.started`);
    const releasePath = `${started}.release`;
    const release = () => writeFileSync(releasePath, "");
    // WaitMsBeforeAsync=500 backgrounds the command so agy keeps the turn open
    // waiting on a background task. On session/cancel, agy 1.5.31's SIGKILL vs
    // FinishTurnAfter race produces either (A) a single full failed update
    // before stopReason "cancelled", or (B) a bare failed update before the
    // reply followed by a fuller failed update after it (7bb). The D unittests
    // in agy.d deterministically cover the B sequence; this native test verifies
    // the real session survives Stop under either observed shape and rejects any
    // other sequence.
    const prompt =
      `run command with timeout 500 ` +
      `touch '${started}' && until test -f '${releasePath}'; do sleep 0.1; done`;
    const runLogStart = existsSync(stopLog)
      ? readFileSync(stopLog, "utf8").length
      : 0;
    try {
      const tid = await client.createTask(agentType, prompt);
      const runningTool = await waitForRunningCommand(client, tid);
      await client.waitFor("agy-stop command starts", () =>
        existsSync(started),
      );
      await client.waitFor("command backgrounds and model replies Done.", () =>
        [...(client.tasks.get(tid)?.blocks.values() ?? [])].some(
          (block) => block.type === "text" && block.text.includes("Done."),
        ),
      );
      const beforeStop = client.frames.length;
      const beforeCancel = readFileSync(stopLog, "utf8").length;
      client.interrupt(tid);
      const outbound = `[agy-${tid}] > `;
      const inbound = `[agy-${tid}] < `;
      type RpcUpdate = {
        sessionUpdate?: string;
        toolCallId?: string;
        status?: string;
        rawOutput?: { exit_code?: number };
        content?: unknown;
      };
      const parseRpcLines = (text: string, prefix: string) =>
        text
          .split("\n")
          .slice(0, -1)
          .filter((line) => line.includes(prefix))
          .map(
            (line) =>
              JSON.parse(line.slice(line.indexOf(prefix) + prefix.length)) as {
                id?: number | string;
                method?: string;
                result?: { stopReason?: string };
                params?: {
                  prompt?: { text?: string }[];
                  update?: RpcUpdate;
                };
              },
          );
      const isTerminalForTool = (update: RpcUpdate | undefined) =>
        update?.sessionUpdate === "tool_call_update" &&
        update.toolCallId === runningTool.itemId &&
        (update.status === "failed" || update.status === "completed");
      const isBareFailed = (update: RpcUpdate | undefined) =>
        update !== undefined &&
        update.status === "failed" &&
        update.rawOutput === undefined &&
        update.content === undefined;
      const isFullCancelFailed = (update: RpcUpdate | undefined) =>
        update !== undefined &&
        update.status === "failed" &&
        update.rawOutput?.exit_code === -1 &&
        !isBareFailed(update);
      const summarizeUpdates = (updates: RpcUpdate[]) =>
        updates
          .map(
            (u) =>
              `${u.status}(bare=${isBareFailed(u)},exit=${u.rawOutput?.exit_code ?? "none"})`,
          )
          .join(", ") || "none";
      const readCancelWindow = (logSlice: string) => {
        const lines = logSlice.split("\n").slice(0, -1);
        const cancelSentIdx = lines.findIndex(
          (line) =>
            line.includes(outbound) &&
            (
              JSON.parse(
                line.slice(line.indexOf(outbound) + outbound.length),
              ) as { method?: string }
            ).method === "session/cancel",
        );
        if (cancelSentIdx < 0) return undefined;
        const rpcsAfterCancel = parseRpcLines(
          `${lines.slice(cancelSentIdx + 1).join("\n")}\n`,
          inbound,
        );
        const cancelReplyIndex = rpcsAfterCancel.findIndex(
          (rpc) => rpc.result?.stopReason === "cancelled",
        );
        if (cancelReplyIndex < 0) return undefined;
        const extract = (slice: typeof rpcsAfterCancel) =>
          slice
            .filter(
              (rpc) =>
                rpc.method === "session/update" &&
                isTerminalForTool(rpc.params?.update),
            )
            .map((rpc) => rpc.params!.update!);
        return {
          beforeReply: extract(rpcsAfterCancel.slice(0, cancelReplyIndex)),
          afterReply: extract(rpcsAfterCancel.slice(cancelReplyIndex + 1)),
        };
      };
      const isCancelResultFrame = (
        frame: (typeof client.frames)[number],
      ) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "item/result" &&
        frame.event.item_id === runningTool.itemId &&
        frame.event.is_error === true &&
        JSON.stringify(frame.event.content).includes(
          "Command was terminated by signal or canceled.",
        );
      await client.waitFor("CyDo sends session/cancel to the worker", () =>
        parseRpcLines(
          readFileSync(stopLog, "utf8").slice(beforeCancel),
          outbound,
        ).some((rpc) => rpc.method === "session/cancel"),
      );
      const interrupted = await client.waitFor("interrupted turn result", () => {
        const offset = client.frames
          .slice(beforeStop)
          .findIndex(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result" &&
              frame.event.subtype === "interrupted",
          );
        return offset >= 0 ? { index: beforeStop + offset } : undefined;
      });
      await client.waitForTurnIdle(tid, (task) => task.alive);
      await client.waitFor(
        "client receives item/result with cancellation output",
        () => client.frames.slice(beforeStop).some(isCancelResultFrame),
      );
      const cancelWindow = await client.waitFor(
        "ACP log records cancelled reply and tool updates",
        () => {
          const w = readCancelWindow(
            readFileSync(stopLog, "utf8").slice(beforeCancel),
          );
          if (!w) return undefined;
          // In shape B (bare failed before reply), wait for the post-reply
          // fuller update to be logged and delivered to the client.
          if (w.beforeReply.length === 1 && isBareFailed(w.beforeReply[0])) {
            if (w.afterReply.length === 0) return undefined;
            if (!client.frames.slice(interrupted.index + 1).some(isCancelResultFrame)) {
              return undefined;
            }
          }
          return w;
        },
      );
      assert.ok(cancelWindow);
      const afterCancelSettle = client.frames.length;
      const taskAfterLate = client.tasks.get(tid);
      assert.ok(taskAfterLate, "task should exist after Stop");
      assert.equal(
        taskAfterLate.alive,
        true,
        "task should remain alive after Stop",
      );
      assert.equal(
        taskAfterLate.isProcessing,
        false,
        "task should remain idle after Stop",
      );
      const postCancelFrames = client.frames.slice(
        interrupted.index + 1,
        afterCancelSettle,
      );
      assert.equal(
        postCancelFrames.some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            (frame.task.isProcessing || !frame.task.alive),
        ),
        false,
        "post-cancel updates must not make the task busy or dead",
      );
      assert.equal(
        postCancelFrames.some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/working",
        ),
        false,
        "post-cancel updates must not emit turn/working",
      );
      const finalTool = client
        .toolBlocks(tid, "agy/run_command")
        .find((block) => block.itemId === runningTool.itemId);
      assert.ok(finalTool?.result, "cancelled command should have a result");
      assert.equal(
        finalTool.result.isError,
        true,
        "cancelled command result should be an error",
      );
      assert.deepEqual(finalTool.result.toolResult, { exitCode: -1 });
      assert.ok(
        JSON.stringify(finalTool.result.content).includes(
          "Command was terminated by signal or canceled.",
        ),
        "cancelled command result should contain cancellation output",
      );
      const reply = "Agy remains available after Stop";
      client.sendMessage(tid, `Please reply with "${reply}"`);
      await waitForReply(client, tid, reply);
      const runLog = await client.waitFor(
        "ACP log records follow-up session/prompt reply",
        () => {
          const text = readFileSync(stopLog, "utf8").slice(runLogStart);
          const followUpReq = parseRpcLines(text, outbound).find(
            (rpc) =>
              rpc.method === "session/prompt" &&
              rpc.params?.prompt?.some((block) => block.text?.includes(reply)),
          );
          if (followUpReq?.id === undefined) return false;
          const replied = parseRpcLines(text, inbound).some(
            (rpc) =>
              rpc.id === followUpReq.id &&
              rpc.result?.stopReason === "end_turn",
          );
          return replied ? text : false;
        },
      );
      const finalWindow = readCancelWindow(
        runLog.slice(beforeCancel - runLogStart),
      );
      assert.ok(
        finalWindow,
        "final synchronized log should contain session/cancel and cancelled reply",
      );
      let wireShape: "A" | "B";
      if (
        finalWindow.beforeReply.length === 1 &&
        isFullCancelFailed(finalWindow.beforeReply[0]) &&
        finalWindow.afterReply.length === 0
      ) {
        wireShape = "A";
      } else if (
        finalWindow.beforeReply.length === 1 &&
        isBareFailed(finalWindow.beforeReply[0]) &&
        finalWindow.afterReply.length === 1 &&
        isFullCancelFailed(finalWindow.afterReply[0])
      ) {
        wireShape = "B";
      } else {
        assert.fail(
          `unexpected ACP tool_call_update sequence for ${runningTool.itemId}: ` +
            `beforeReply=[${summarizeUpdates(finalWindow.beforeReply)}], ` +
            `afterReply=[${summarizeUpdates(finalWindow.afterReply)}]`,
        );
      }
      console.log(
        `[agy-stop] observed wire shape ${wireShape} for ${runningTool.itemId}`,
      );
      const completedCount = client.frames.filter(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "item/completed" &&
          frame.event.item_id === runningTool.itemId,
      ).length;
      assert.equal(
        completedCount,
        1,
        "cancelled command should emit exactly one item/completed",
      );
      assert.equal(
        runLog.includes("Session ending"),
        false,
        "stop log should not record Session ending",
      );
      assert.equal(
        runLog.includes("without a CyDo prompt"),
        false,
        "stop log should not record unsolicited output",
      );
      const initCount = parseRpcLines(runLog, outbound).filter(
        (rpc) => rpc.method === "initialize",
      ).length;
      assert.equal(
        initCount,
        1,
        "worker should initialize once without respawning after Stop",
      );
      const postStopTypes = client.frames
        .slice(beforeStop)
        .flatMap((frame) =>
          "event" in frame && frame.tid === tid ? [frame.event.type] : [],
        );
      assert.equal(
        postStopTypes.includes("process/exit"),
        false,
        "worker should not exit after Stop",
      );
      assert.equal(
        postStopTypes.includes("session/init"),
        false,
        "worker should not re-initialize after Stop",
      );
      assert.equal(
        postStopTypes.includes("cydo/task_diagnostic"),
        false,
        "Stop should not emit a task diagnostic",
      );
    } finally {
      release();
    }
  },
);

// Exercises isolation between agy tasks during a worker kill and recovery.
harnessTest(
  "killed task resumes on a user prompt without advancing another task",
  {
    only: ["agy"],
    because:
      "Exercises isolation between agy tasks during a worker kill and recovery",
  },
  async ({ client, agentType, backend }) => {
    const bGate = blockedCommand(backend.wsDir, "agy-survivor");
    const finished = `${bGate.started}.finished`;
    // A growing marker proves the original shell is still running across PID namespaces.
    const bPrompt =
      `run command with timeout 600000 until test -f '${bGate.releasePath}'; ` +
      `do printf . >> '${bGate.started}'; sleep 0.1; done && ` +
      `touch '${finished}'`;
    const b = await client.createTask(agentType, bPrompt);
    const runningCommand = await waitForRunningCommand(client, b);
    const survivorCommand = () =>
      client
        .toolBlocks(b, "agy/run_command")
        .find((block) => block.itemId === runningCommand.itemId);
    await bGate.waitForStart(client);
    const { original: bOriginal, afterInitial: bAfterInitial } =
      originalGeminiPrompt(bPrompt);
    const bRunningOffset = readGeminiRequests().length;

    const aGate = blockedCommand(backend.wsDir, "agy-killed");
    const a = await client.createTask(agentType, aGate.prompt);
    await waitForRunningCommand(client, a);
    await aGate.waitForStart(client);
    const { original: aOriginal, afterInitial: aAfterInitial } =
      originalGeminiPrompt(aGate.prompt);

    // The pinned CLI caps WaitMsBeforeAsync at 10 s, so Kill follows the old worker's async model request.
    await waitForAsyncToolOutput(
      client,
      "killed worker sends its native async tool output",
      aOriginal,
      aAfterInitial,
    );
    const beforeKill = client.frames.length;
    await killTask(client, a);
    await client.waitFor("worker exited from Kill", () =>
      client.frames
        .slice(beforeKill)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === a &&
            frame.event.type === "process/exit" &&
            frame.event.code === -9,
        ),
    );
    const aRestartOffset = readGeminiRequests().length;
    const prompt = 'reply with "killed task recovered"';
    client.sendMessage(a, prompt);
    await waitForReply(client, a, "killed task recovered");
    assertFirstPrompt(aOriginal, aRestartOffset, prompt);

    // Let the pinned CLI report the async command while the gate is still closed.
    await waitForAsyncToolOutput(
      client,
      "survivor sends its native async tool output",
      bOriginal,
      bAfterInitial,
    );

    assert.equal(
      existsSync(bGate.releasePath),
      false,
      "survivor was released early",
    );
    assert.equal(
      existsSync(finished),
      false,
      "survivor command finished early",
    );
    const beforeHeartbeat = statSync(bGate.started).size;
    await client.waitFor(
      "survivor shell keeps running after Kill and resume",
      () => statSync(bGate.started).size > beforeHeartbeat,
    );
    assert.equal(client.tasks.get(b)?.isProcessing, true);
    // The intermediate turn/stop of the async-output pass marks the backgrounded
    // block completed, so the absence of a result shows the command is still running.
    const survivor = survivorCommand();
    assert.ok(survivor);
    assert.equal(survivor.result, undefined);

    const bReleaseOffset = readGeminiRequests().length;
    bGate.release();
    await client.waitForTurnIdle(b);
    const bIdleOffset = readGeminiRequests().length;
    const result = await client.waitFor(
      "original survivor command returns a result",
      () => survivorCommand()?.result,
    );
    assert.ok(
      existsSync(finished),
      "original survivor command reached its end",
    );

    // Keep observing the capture while the survivor is idle and the other task runs.
    const followUpReply = "survivor isolation confirmed";
    const followUpPrompt = `reply with "${followUpReply}"`;
    client.sendMessage(a, followUpPrompt);
    await waitForReply(client, a, followUpReply);

    // While the initial turn is active, agy may send a native async tool result.
    // The pinned CLI can also make more than one request for the initial prompt.
    for (const [index, request] of readGeminiRequests().entries()) {
      if (!belongsToGeminiConversation(request, bOriginal)) continue;
      assert.ok(
        ![aOriginal, prompt, followUpPrompt].some((text) =>
          belongsToGeminiConversation(request, text),
        ),
        "Gemini request mixes the survivor and killed conversations",
      );
      assert.ok(
        index < bIdleOffset,
        "survivor made a Gemini request while idle",
      );
      if (index >= bRunningOffset) {
        const toolOutput =
          request.isToolOutput && request.userText === bOriginal;
        // The native completion notification has no user prompt.
        const completionNotice =
          index >= bReleaseOffset && request.userText === null;
        assert.ok(
          toolOutput || completionNotice,
          "survivor made a Gemini request outside its original prompt",
        );
      }
    }
    assert.equal(result.isError ?? false, false);
  },
);

// Exercises the cross-process lock used by Antigravity's driver-served history.
harnessTest(
  "export rejects a live agy conversation before loading it",
  {
    only: ["agy"],
    because: "Antigravity serializes native conversation workers",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "agy-busy-export");
    const tid = await client.createTask(agentType, gate.prompt);
    await gate.waitForStart(client);
    const output = join(backend.workDir, "busy-agy.html");
    const result = spawnSync(
      backend.executable,
      ["export-html", String(tid), "--output", output],
      {
        cwd: backend.workDir,
        env: backend.env,
        encoding: "utf8",
        timeout: hangTimeout,
      },
    );
    assert.ifError(result.error);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Export its history after the worker exits/);
    assert.throws(() => lstatSync(output), { code: "ENOENT" });
    assert.equal(client.tasks.get(tid)?.isProcessing, true);
    gate.release();
    await waitForReply(client, tid, "Done.");
  },
);

// Exercises Antigravity's OAuth requirement when export loads a cold conversation.
harnessTest(
  "cold agy export refuses ADC",
  {
    only: ["agy"],
    because:
      "Checks Antigravity's AGY_ADC_AUTH refusal during native history export",
    cydoConfig: `
default_agent: agy
agents:
  agy:
    driver: agy
    sandbox:
      env:
        AGY_ADC_AUTH: '{{ env.AGY_ADC_AUTH if "AGY_ADC_AUTH" in env else "" }}'
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    const reply = "Agy cold export marker";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${reply}"`,
    );
    await waitForReply(client, tid, reply);
    assert.ok(lookupTaskSession(tid).sessionId);

    client.disconnect();
    await backend.stop();

    const output = join(backend.workDir, "cold-agy.html");
    const result = spawnSync(
      backend.executable,
      ["export-html", String(tid), "--output", output],
      {
        cwd: backend.workDir,
        env: { ...backend.env, AGY_ADC_AUTH: "1" },
        encoding: "utf8",
        timeout: hangTimeout,
      },
    );
    assert.ifError(result.error);
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, /Antigravity requires Google account sign-in/);
    assert.match(result.stderr, /Remove AGY_ADC_AUTH/);
    assert.throws(() => lstatSync(output), { code: "ENOENT" });
  },
);

// Exercises agy's shared native conversations, global native_titles opt-out, and one-shot cleanup.
const titleOptOutLog = "/tmp/agy-recovery-title-opt-out.log";
harnessTest(
  "title generation leaves no importable conversation behind",
  {
    only: ["agy"],
    because: "Checks agy's app-data layout and one-shot cleanup",
    backendLogPath: titleOptOutLog,
    cydoConfig: `default_agent: agy
native_titles: false
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    const profile = backend.env.ANTIGRAVITY_APP_DATA_DIR;
    assert.ok(profile, "the fixture must set the agy profile");
    const title = "Agy Recovery Layout";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${title}"`,
    );

    await waitForReply(client, tid, title);
    await client.waitFor(
      "generated title",
      () => client.tasks.get(tid)?.title === title,
    );
    await client.waitFor("agy-oneshot spawn logged", () =>
      /agent process spawned: agy-oneshot/.test(readBackendLog(titleOptOutLog)),
    );
    const prefix = `[agy-${tid}] < `;
    await client.waitFor("Antigravity reports its native title frame", () => {
      return readBackendLog(titleOptOutLog)
        .split("\n")
        .filter((line) => line.includes(prefix))
        .some((line) => {
          const rpc = JSON.parse(
            line.slice(line.indexOf(prefix) + prefix.length),
          );
          return (
            rpc.method === "session/update" &&
            rpc.params?.update?.sessionUpdate === "session_info_update"
          );
        });
    });
    await client.reloadHistory(tid);
    assert.equal(client.tasks.get(tid)?.title, title);

    const { sessionId } = lookupTaskSession(tid);
    client.disconnect();
    await backend.stop();

    const unexpected = readdirSync(dirname(profile)).filter((name) =>
      /^cydo-(task|history|oneshot|disposable)-/.test(name),
    );
    assert.deepEqual(unexpected, []);
    const conversationDbs = readdirSync(join(profile, "conversations")).filter(
      (name) => name.endsWith(".db"),
    );
    assert.deepEqual(conversationDbs, [`${sessionId}.db`]);
    assert.deepEqual(readdirSync(join(profile, "brain")), [sessionId]);
  },
);

// Exercises Antigravity's driver-served history after its live worker exits.
harnessTest(
  "agy history restores a plain follow-up after End",
  {
    only: ["agy"],
    because: "Antigravity replays prompts through native ACP session updates",
  },
  async ({ client, agentType }) => {
    const firstReply = "Agy history first reply";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${firstReply}"`,
    );
    await waitForReply(client, tid, firstReply);

    const prompt = "Agy history plain follow-up marker";
    client.sendMessage(tid, prompt);
    await waitForReply(client, tid, prompt);

    const beforeEnd = client.frames.length;
    await endTask(client, tid);
    await client.waitFor("End reloads agy history", () =>
      client.frames
        .slice(beforeEnd)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === tid,
        ),
    );
    await client.waitForHistory();

    await expect(
      (await messageListView(client, tid)).locator(".message.user-message", {
        hasText: prompt,
      }),
    ).toHaveCount(1);
  },
);
