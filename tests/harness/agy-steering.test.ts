import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest } from "../lib/harness";
import { queryLiveBackendDb } from "../lib/history";
import { endTask } from "../lib/session-lifecycle";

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

function waitForPromptEcho(
  client: HarnessClient,
  tid: number,
  offset: number,
  correlation: string,
  steering?: true,
) {
  return client.waitFor(
    steering ? "live steering echo" : "live prompt echo",
    () =>
      client.frames
        .slice(offset)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "item/started" &&
            frame.event.item_type === "user_message" &&
            frame.event.correlation_id === correlation &&
            (!steering || frame.event.is_steering),
        ),
  );
}

function waitForInterrupted(
  client: HarnessClient,
  tid: number,
  offset: number,
) {
  return client.waitFor("interrupted turn result", () =>
    client.frames
      .slice(offset)
      .some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result" &&
          frame.event.subtype === "interrupted",
      ),
  );
}

function assertNoSessionFailure(client: HarnessClient, tid: number) {
  for (const frame of client.frames) {
    if (
      "event" in frame &&
      frame.tid === tid &&
      frame.event.type === "cydo/task_diagnostic" &&
      frame.event.subject === "Antigravity session failed"
    ) {
      assert.fail(`${frame.event.subject}. ${frame.event.body}`);
    }
  }
}

function readAcpLog(log: string, tid: number, offset = 0) {
  const outbound = `[agy-${tid}] > `;
  const inbound = `[agy-${tid}] < `;
  return readFileSync(log, "utf8")
    .slice(offset)
    .split("\n")
    .slice(0, -1)
    .flatMap((line) => {
      const sent = line.includes(outbound);
      const prefix = sent ? outbound : inbound;
      const start = line.indexOf(prefix);
      if (start === -1) return [];
      const rpc: {
        method?: string;
        id?: number;
        result?: { usage?: { outputTokens: number } };
        params?: {
          update?: {
            sessionUpdate: string;
            toolCallId?: string;
            status?: string;
            content?: { text?: string };
          };
        };
      } = JSON.parse(line.slice(start + prefix.length));
      return [{ sent, rpc }];
    });
}

const steerHistoryLog = "/tmp/cydo-agy-steer-history.log";

// Exercises native agy steering and both driver-served history paths.
harnessTest(
  "agy reload restores a steer during a blocked command",
  {
    only: ["agy"],
    because: "Antigravity hands a running turn to an overlapping ACP prompt",
    backendLogPath: steerHistoryLog,
  },
  async ({ client, agentType, backend }) => {
    const db = join(backend.workDir, "data/cydo/cydo.db");
    const recordedOutput = () =>
      queryLiveBackendDb<{ output: number }>(
        db,
        "SELECT coalesce(sum(output), 0) AS output FROM token_usage_buckets WHERE account = 'agy' AND origin = 0",
      )[0]!.output;
    let previousOutput = recordedOutput();
    let logOffset = 0;
    const freshGate = blockedCommand(backend.wsDir, "agy-steer-history");
    const tid = await client.createTask(agentType, freshGate.prompt);
    const expectedPrompts: string[] = [];
    for (const owner of ["fresh", "resumed"]) {
      const gate =
        owner === "fresh"
          ? freshGate
          : blockedCommand(backend.wsDir, "agy-resumed-steer-history");
      const reply = `Agy consumed the ${owner} history steer`;
      const steer = `reply with "${reply}"`;
      expectedPrompts.push(gate.prompt, steer);
      try {
        if (owner === "resumed") client.sendMessage(tid, gate.prompt);
        await waitForRunningCommand(client, tid);
        await gate.waitForStart(client);
        const offset = client.frames.length;
        const correlation = client.sendMessage(tid, steer);
        await waitForPromptEcho(client, tid, offset, correlation, true);
        gate.release();
        await waitForReply(client, tid, reply);

        const acp = readAcpLog(steerHistoryLog, tid, logOffset);
        const promptIds = new Set(
          acp
            .filter(({ sent, rpc }) => sent && rpc.method === "session/prompt")
            .map(({ rpc }) => rpc.id),
        );
        assert.equal(promptIds.size, 2);
        const outputs = acp.flatMap(({ sent, rpc }) =>
          !sent && promptIds.has(rpc.id) && rpc.result?.usage
            ? [rpc.result.usage.outputTokens]
            : [],
        );
        assert.equal(outputs.length, 2);
        assert.ok(outputs.every((output) => output > 0));
        const totalOutput = recordedOutput();
        assert.equal(
          totalOutput - previousOutput,
          outputs.reduce((total, output) => total + output, 0),
        );
        previousOutput = totalOutput;

        await expect(
          (await messageListView(client, tid)).locator(".message.user-message", {
            hasText: steer,
          }),
        ).toHaveCount(1);

        for (const phase of ["live", "offline"]) {
          if (phase === "offline") {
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
          }
          const snapshot = await client.reloadHistory(tid);
          const userRows = snapshot.messages.filter(
            (message) => message.type === "user",
          );
          assert.equal(userRows.length, expectedPrompts.length);
          for (const [index, row] of userRows.entries()) {
            assert.ok(
              row.content
                .map((block) => block.text)
                .join("")
                .includes(expectedPrompts[index]!),
              `${owner}/${phase} user row ${index + 1} is out of order`,
            );
          }
          const steerRow = userRows.at(-1)!;
          assert.equal(
            steerRow.correlationId,
            phase === "live" ? correlation : undefined,
          );
          assert.equal(steerRow.isSteering ?? false, phase === "live");
          await expect(
            (await messageListView(client, tid)).locator(".message.user-message", {
              hasText: steer,
            }),
          ).toHaveCount(1);
        }
        logOffset = readFileSync(steerHistoryLog, "utf8").length;
      } finally {
        gate.release();
      }
    }
  },
);

const steerStopLog = "/tmp/cydo-agy-steer-stop.log";

// Exercise the Antigravity handoff/cancel boundary over the real ACP transport.
harnessTest(
  "Stop right after a steer never fails the agy session",
  {
    only: ["agy"],
    because:
      "Checks Antigravity's cancel ordering across overlapping ACP prompts",
    backendLogPath: steerStopLog,
  },
  async ({ client, agentType, backend }) => {
    const initialReply = "Agy ready for repeated Stop";
    const tid = await client.createTask(
      agentType,
      `reply with "${initialReply}"`,
    );
    await waitForReply(client, tid, initialReply);

    for (let iteration = 0; iteration < 6; iteration++) {
      const gate = blockedCommand(backend.wsDir, "agy-steer-stop");
      try {
        client.sendMessage(tid, gate.prompt);
        await waitForRunningCommand(client, tid);
        await gate.waitForStart(client);
        const offset = client.frames.length;
        const steer = `reply with "agy Stop steer ${iteration}"`;
        const correlation = client.sendMessage(tid, steer);
        if (iteration % 2 !== 0)
          await waitForPromptEcho(client, tid, offset, correlation, true);
        client.interrupt(tid);
        await waitForInterrupted(client, tid, offset);
        gate.release();
        // If Stop won the drain, the queued item becomes the next prompt.
        await waitForPromptEcho(client, tid, offset, correlation);
        await client.waitForTurnIdle(tid, (task) => task.alive);
        assertNoSessionFailure(client, tid);
        await expect(
          (await messageListView(client, tid)).locator(".message.user-message", {
            hasText: steer,
          }),
        ).toHaveCount(1);
      } finally {
        gate.release();
      }
    }

    const reply = "Agy survived all six steering interruptions";
    client.sendMessage(tid, `reply with "${reply}"`);
    await waitForReply(client, tid, reply);
    assertNoSessionFailure(client, tid);

    const outstanding = new Set<number>();
    let cancellations = 0;
    for (const { sent, rpc } of readAcpLog(steerStopLog, tid)) {
      if (sent && rpc.method === "session/prompt") {
        assert.ok(typeof rpc.id === "number");
        assert.ok(
          outstanding.size < 2,
          `prompt sent with outstanding prompts ${[...outstanding].join(", ")}`,
        );
        outstanding.add(rpc.id);
      } else if (sent && rpc.method === "session/cancel") {
        cancellations++;
        assert.ok(
          outstanding.size <= 1,
          `cancel sent with outstanding prompts ${[...outstanding].join(", ")}`,
        );
      } else if (!sent && rpc.method === undefined && rpc.id !== undefined) {
        outstanding.delete(rpc.id);
      }
    }
    assert.equal(cancellations, 6);
  },
);

const postStopLog = "/tmp/cydo-agy-post-steer-stop.log";
const png = Uint8Array.from(
  Buffer.from(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==",
    "base64",
  ),
);

// Antigravity can echo the next prompt after a steered Stop without its image.
harnessTest(
  "agy folds its echo of the first prompt after a steered Stop",
  {
    only: ["agy"],
    because: "Checks Antigravity's native post-cancel ACP echo",
    backendLogPath: postStopLog,
  },
  async ({ client, agentType, backend }) => {
    const ready = "Agy ready for post-Stop prompts";
    const tid = await client.createTask(agentType, `reply with "${ready}"`);
    await waitForReply(client, tid, ready);
    let echoes = 0;

    for (const withImage of [false, true]) {
      const gate = blockedCommand(backend.wsDir, "agy-post-steer-stop");
      try {
        client.sendMessage(tid, gate.prompt);
        await waitForRunningCommand(client, tid);
        await gate.waitForStart(client);
        const offset = client.frames.length;
        const correlation = client.sendMessage(
          tid,
          "reply with Interrupted steer",
        );
        await waitForPromptEcho(client, tid, offset, correlation, true);
        client.interrupt(tid);
        await waitForInterrupted(client, tid, offset);
        await client.waitForTurnIdle(tid, (task) => task.alive);
      } finally {
        gate.release();
      }

      const reply = withImage
        ? "Agy post-Stop image reply"
        : "Agy post-Stop text reply";
      const prompt = `reply with "${reply}"`;
      const imageId = crypto.randomUUID();
      if (withImage) {
        await client.uploadDraftImage(
          tid,
          imageId,
          "post-stop.png",
          "image/png",
          png,
        );
        await client.waitFor("uploaded draft image", () =>
          client.tasks
            .get(tid)
            ?.serverDraftImages.images.some((image) => image.id === imageId),
        );
      }
      const logOffset = readFileSync(postStopLog, "utf8").length;
      const frameOffset = client.frames.length;
      const correlation = client.sendMessage(
        tid,
        prompt,
        withImage ? [{ type: "draft_image", id: imageId }] : [],
      );
      await waitForPromptEcho(client, tid, frameOffset, correlation);
      const result = await client.waitFor("post-Stop turn result", () =>
        client.frames
          .slice(frameOffset)
          .find(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result",
          ),
      );
      assert.ok("event" in result && result.event.type === "turn/result");
      assert.equal(result.event.is_error, false);
      await waitForReply(client, tid, reply);
      assert.ok(client.tasks.get(tid)?.alive);
      assertNoSessionFailure(client, tid);
      const row = (await messageListView(client, tid)).locator(
        ".message.user-message",
        {
          hasText: prompt,
        },
      );
      await expect(row).toHaveCount(1);
      await expect(row.locator("img.user-image")).toHaveCount(
        withImage ? 1 : 0,
      );

      const nativeEchoes = readAcpLog(postStopLog, tid, logOffset)
        .filter(
          ({ sent, rpc }) =>
            !sent &&
            rpc.method === "session/update" &&
            rpc.params?.update?.sessionUpdate === "user_message_chunk",
        )
        .map(({ rpc }) => rpc);
      if (nativeEchoes.length !== 0) {
        assert.ok("seq" in result && typeof result.seq === "number");
        const url = new URL(serverEndpoints.rawSource, backend.baseURL);
        url.search = new URLSearchParams({
          tid: String(tid),
          seq: String(result.seq),
        }).toString();
        const response = await fetch(url);
        assert.ok(response.ok, `Turn result source: HTTP ${response.status}`);
        const raw: unknown = await response.json();
        assert.ok(Array.isArray(raw), "Expected bundled turn result source");
        for (const echo of nativeEchoes) {
          assert.ok(echo.params?.update?.content?.text?.includes(prompt));
          assert.partialDeepStrictEqual(raw, [echo]);
          echoes++;
        }
      }
    }
    assert.ok(echoes > 0, "Antigravity emitted no post-Stop prompt echo");
  },
);

const askRootPermissionConfig = `default_agent: agy
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  agy: {driver: agy}
`;

const preHandoffKillLog = "/tmp/cydo-agy-pre-handoff-kill.log";

// A pending root permission keeps the sealed message in CyDo's outbox.
harnessTest(
  "agy Kill recovers a steer queued behind a root permission",
  {
    only: ["agy"],
    because: "Antigravity holds steering while its root permission is pending",
    backendLogPath: preHandoffKillLog,
    cydoConfig: askRootPermissionConfig,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "run command printf agy-pending-permission",
      "blank",
    );
    await client.waitFor("root permission holds input", () => {
      const task = client.tasks.get(tid);
      return task?.inputState === "busy" && task.pendingPermission != null;
    });

    const steer = 'reply with "agy-queued-before-kill"';
    const offset = client.frames.length;
    const id = client.seal(tid, client.tasks.get(tid)!.draftRev, steer);
    await client.waitFor("steer is sealed and pending", () =>
      client.frames
        .slice(offset)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "seal" &&
            frame.outbox?.some((item) => item.id === id),
        ),
    );
    assert.equal(client.tasks.get(tid)?.inputState, "busy");
    assert.equal(
      readAcpLog(preHandoffKillLog, tid).filter(
        ({ sent, rpc }) => sent && rpc.method === "session/prompt",
      ).length,
      1,
    );

    client.killTask(tid, "task");
    await client.waitFor("Kill returns the sealed message", () =>
      client.frames
        .slice(offset)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "return" &&
            frame.text === steer,
        ),
    );
    assert.ok(
      !client.frames
        .slice(offset)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "drain",
        ),
    );
    await client.waitFor("Kill returns the steer to the composer", () => {
      const task = client.tasks.get(tid);
      return task?.inputState === "stopped" && !task.alive && task.serverDraft === steer;
    });
    const reloaded = await client.reloadHistory(tid);
    assert.equal(reloaded.serverDraft, steer);
    assert.equal(reloaded.inputState, "stopped");
    assert.deepEqual(reloaded.outbox, []);
  },
);

// Antigravity confirms a native permission answer with a root tool update.
harnessTest(
  "agy drains queued steering after a root permission answer",
  {
    only: ["agy"],
    because: "Checks native Antigravity permission and handoff ordering",
    backendLogPath: preHandoffKillLog,
    cydoConfig: askRootPermissionConfig,
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "agy-permission-steer");
    const tid = await client.createTask(agentType, gate.prompt, "blank");
    try {
      const toolUseId = await client.waitFor(
        "root permission holds input",
        () => {
          const task = client.tasks.get(tid);
          return (
            task?.inputState === "busy" && task.pendingPermission?.toolUseId
          );
        }
      );
      const offset = client.frames.length;
      const marker = "Agy accepted the queued steer after permission";
      const steer = `reply with "${marker}"`;
      const id = client.seal(tid, client.tasks.get(tid)!.draftRev, steer);
      await client.waitFor("steer is sealed behind root permission", () =>
        client.frames
          .slice(offset)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "draft_updated" &&
              frame.tid === tid &&
              frame.op === "seal" &&
              frame.outbox?.some((item) => item.id === id)
          )
      );
      const promptWrites = () =>
        readAcpLog(preHandoffKillLog, tid).filter(
          ({ sent, rpc }) => sent && rpc.method === "session/prompt"
        );
      assert.equal(promptWrites().length, 1);
      const beforeAnswer = readFileSync(preHandoffKillLog, "utf8").length;

      client.send({
        type: "permission_prompt_response",
        correlation_id: crypto.randomUUID(),
        tid,
        tool_use_id: toolUseId,
        content: JSON.stringify({ behavior: "allow" }),
      });
      await client.waitFor("steer is handed off after permission", () => {
        for (const frame of client.frames.slice(offset)) {
          if (!("tid" in frame) || frame.tid !== tid) continue;
          if (
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.op === "return"
          ) {
            assert.fail(`Steer returned to composer: ${frame.reason}`);
          }
          if (
            "event" in frame &&
            frame.event.type === "item/started" &&
            frame.event.item_type === "user_message" &&
            frame.event.correlation_id === id
          ) {
            assert.equal(frame.event.is_steering, true);
            return true;
          }
        }
        return false;
      });
      const messages = readAcpLog(preHandoffKillLog, tid, beforeAnswer);
      const confirmation = messages.findIndex(
        ({ sent, rpc }) =>
          !sent &&
          rpc.params?.update?.sessionUpdate === "tool_call_update" &&
          rpc.params.update.toolCallId === toolUseId &&
          rpc.params.update.status === "in_progress"
      );
      const write = messages.findIndex(
        ({ sent, rpc }) => sent && rpc.method === "session/prompt"
      );
      assert.ok(confirmation >= 0 && confirmation < write);
      assert.equal(promptWrites().length, 2);

      gate.release();
      await waitForReply(client, tid, marker);
      assertNoSessionFailure(client, tid);
    } finally {
      gate.release();
    }
  }
);
