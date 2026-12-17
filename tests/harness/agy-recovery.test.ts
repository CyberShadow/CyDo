import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  existsSync,
  lstatSync,
  readdirSync,
  readFileSync,
  statSync,
} from "node:fs";
import { dirname, join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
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
    const gate = blockedCommand(backend.wsDir, "agy-stop");
    try {
      const tid = await client.createTask(agentType, gate.prompt);
      await waitForRunningCommand(client, tid);
      await gate.waitForStart(client);
      const beforeStop = client.frames.length;
      const beforeCancel = readFileSync(stopLog, "utf8").length;
      client.interrupt(tid);
      const outbound = `[agy-${tid}] > `;
      await client.waitFor("CyDo sends session/cancel to the worker", () =>
        readFileSync(stopLog, "utf8")
          .slice(beforeCancel)
          .split("\n")
          .slice(0, -1)
          .filter((line) => line.includes(outbound))
          .some((line) => {
            const rpc: { method?: string } = JSON.parse(
              line.slice(line.indexOf(outbound) + outbound.length),
            );
            return rpc.method === "session/cancel";
          }),
      );
      await client.waitFor("interrupted turn result", () =>
        client.frames.slice(beforeStop).some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            frame.event.subtype === "interrupted",
        ),
      );
      await client.waitForTurnIdle(tid, (task) => task.alive);
      const reply = "Agy remains available after Stop";
      client.sendMessage(tid, `Please reply with "${reply}"`);
      await waitForReply(client, tid, reply);
    } finally {
      gate.release();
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
    const { original: bOriginal } = originalGeminiPrompt(bPrompt);
    const bRunningOffset = readGeminiRequests().length;

    const aGate = blockedCommand(backend.wsDir, "agy-killed");
    const a = await client.createTask(agentType, aGate.prompt);
    await waitForRunningCommand(client, a);
    await aGate.waitForStart(client);
    const { original: aOriginal } = originalGeminiPrompt(aGate.prompt);

    const aRestartOffset = readGeminiRequests().length;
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
    const prompt = 'reply with "killed task recovered"';
    client.sendMessage(a, prompt);
    await waitForReply(client, a, "killed task recovered");
    assertFirstPrompt(aOriginal, aRestartOffset, prompt);

    // Let the pinned CLI report the async command while the gate is still closed.
    await client.waitFor("survivor sends its native async tool output", () =>
      readGeminiRequests()
        .slice(bRunningOffset)
        .some(
          (request) =>
            request.isToolOutput &&
            belongsToGeminiConversation(request, bOriginal),
        ),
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
    assert.match(
      readFileSync(titleOptOutLog, "utf8"),
      /agent process spawned: agy-oneshot/,
    );
    const prefix = `[agy-${tid}] < `;
    await client.waitFor("Antigravity reports its native title frame", () => {
      if (!existsSync(titleOptOutLog)) return false;
      return readFileSync(titleOptOutLog, "utf8")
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
      messageListView(client, tid).locator(".message.user-message", {
        hasText: prompt,
      }),
    ).toHaveCount(1);
  },
);
