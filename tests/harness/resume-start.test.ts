import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import type { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";
import { defaultBackendDbPath, queryLiveBackendDb } from "../lib/history";

async function stoppedAcceptedTask(client: HarnessClient, agentType: string) {
  const tid = await client.createTask(
    agentType,
    'Please reply with "resume-ready"',
  );
  await client.waitForTurnIdle(tid, (task) =>
    task.messages.some((message) => message.type === "assistant"),
  );
  client.closeStdin(tid);
  await client.waitFor("accepted task stopped and resumable", () => {
    const task = client.tasks.get(tid);
    return (
      task?.inputState === "stopped" &&
      !task.alive &&
      task.status !== "alive" &&
      task.resumable
    );
  });
  return tid;
}

function beginResume(client: HarnessClient, tid: number) {
  const correlation_id = crypto.randomUUID();
  client["send"]({ type: "resume", tid, correlation_id });
  return client.waitFor("correlated Resume result", () => {
    for (const frame of client.frames) {
      if (
        "type" in frame &&
        frame.type === "task_write_result" &&
        frame.tid === tid &&
        frame.correlation_id === correlation_id
      )
        return frame;
    }
  });
}

harnessTest(
  "Resume of a stopped accepted task replies ok once the agent is ready",
  {},
  async ({ client, agentType }) => {
    const tid = await stoppedAcceptedTask(client, agentType);
    const cursor = client.frames.length;
    const result = await beginResume(client, tid);
    assert.equal(result.error, undefined);
    const latestSnapshot = client.frames
      .slice(cursor, client.frames.indexOf(result))
      .reverse()
      .find(
        (frame) =>
          "type" in frame &&
          frame.type === "task_updated" &&
          frame.task.tid === tid,
      );
    assert.ok(latestSnapshot && "task" in latestSnapshot);
    assert.equal(latestSnapshot.task.input_state, "ready");
  },
);

async function sendWhileBackendStopped<T>(
  client: HarnessClient,
  pid: number,
  send: () => T,
): Promise<T> {
  // Put the requests on one socket before the backend can grant a wake.
  process.kill(pid, "SIGSTOP");
  try {
    await client.waitFor("backend paused before reading commands", () =>
      /^State:\s+T/m.test(readFileSync(`/proc/${pid}/status`, "utf8")),
    );
    const requests = send();
    await client.waitFor(
      "requests written to the socket",
      () => client["socket"]!.bufferedAmount === 0,
    );
    await delay(50);
    return requests;
  } finally {
    process.kill(pid, "SIGCONT");
  }
}

async function assertQueuedResumeCancelled(
  client: HarnessClient,
  agentType: string,
  pid: number,
  fenced: boolean,
) {
  const tid = await stoppedAcceptedTask(client, agentType);
  if (fenced) {
    client.killTask(tid, "subtree");
    await client.reloadHistory(tid);
  }
  const original = client.tasks.get(tid)!;
  const cursor = client.frames.length;

  const { resume } = await sendWhileBackendStopped(client, pid, () => {
    const resume = beginResume(client, tid);
    if (fenced) client.killTask(tid, "task");
    else client.closeStdin(tid);
    return { resume };
  });

  assert.equal(
    (await resume).error,
    "superseded by a later end of the session",
  );
  const stopped = await client.reloadHistory(tid);
  assert.equal(stopped.inputState, "stopped");
  assert.equal(stopped.status, original.status);
  const [row] = queryLiveBackendDb<{ status: string }>(
    defaultBackendDbPath,
    `SELECT status FROM tasks WHERE tid=${tid}`,
  );
  assert.equal(row?.status, original.status);
  assert.ok(
    !client.frames
      .slice(cursor)
      .some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_updated" &&
          frame.task.tid === tid &&
          (frame.task.alive || frame.task.status === "alive"),
      ),
  );
}

harnessTest(
  "End during a queued Resume leaves the task stopped",
  {},
  async ({ client, agentType, backend }) => {
    await assertQueuedResumeCancelled(client, agentType, backend.pid, false);
  },
);

harnessTest(
  "Task Kill cancels a Resume queued after subtree Kill",
  {},
  async ({ client, agentType, backend }) => {
    await assertQueuedResumeCancelled(client, agentType, backend.pid, true);
  },
);

async function assertNoReplacement(
  client: HarnessClient,
  tid: number,
  status: string,
  cursor: number,
) {
  const stopped = await client.reloadHistory(tid);
  assert.equal(stopped.inputState, "stopped");
  assert.equal(stopped.status, status);
  assert.ok(
    !client.frames
      .slice(cursor)
      .some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_updated" &&
          frame.task.tid === tid &&
          frame.task.alive,
      ),
  );
}

harnessTest(
  "Fresh Resumes remain cancellable behind a stale fenced wake",
  {},
  async ({ client, agentType, backend }) => {
    for (const stop of ["task Kill", "End", "none"]) {
      const tid = await stoppedAcceptedTask(client, agentType);
      const status = client.tasks.get(tid)!.status;
      const cursor = client.frames.length;
      const { stale, first, second } = await sendWhileBackendStopped(
        client,
        backend.pid,
        () => {
          const stale = beginResume(client, tid);
          client.killTask(tid, "subtree");
          const first = beginResume(client, tid);
          const second = beginResume(client, tid);
          if (stop === "task Kill") client.killTask(tid, "task");
          if (stop === "End") client.closeStdin(tid);
          return { stale, first, second };
        },
      );
      const replies = await Promise.all([stale, first, second]);
      assert.ok(replies[0].error, stop);
      if (stop === "none") {
        assert.deepEqual(
          replies.slice(1).map((reply) => reply.error),
          [undefined, undefined],
        );
        assert.equal(client.tasks.get(tid)?.inputState, "ready");
        client.closeStdin(tid);
        await client.waitFor(
          "replacement stopped after control",
          () => client.tasks.get(tid)?.inputState === "stopped",
        );
      } else {
        for (const reply of replies.slice(1))
          assert.equal(
            reply.error,
            "superseded by a later end of the session",
            stop,
          );
        await assertNoReplacement(client, tid, status, cursor);
      }
    }
  },
);

harnessTest(
  "A stop cancels a browser submission and Resume behind a stale fenced wake",
  {},
  async ({ client, agentType, backend }) => {
    for (const stop of ["task Kill", "End"]) {
      const tid = await stoppedAcceptedTask(client, agentType);
      const status = client.tasks.get(tid)!.status;
      await client.reloadHistory(tid);
      const cursor = client.frames.length;
      const { stale, joined, nonce } = await sendWhileBackendStopped(
        client,
        backend.pid,
        () => {
          const stale = beginResume(client, tid);
          client.killTask(tid, "subtree");
          const nonce = client.sendMessage(
            tid,
            "Please reply with fenced-browser-marker",
            [],
            { expectRejection: true },
          );
          const joined = beginResume(client, tid);
          if (stop === "task Kill") client.killTask(tid, "task");
          else client.closeStdin(tid);
          return { stale, joined, nonce };
        },
      );
      const replies = await Promise.all([stale, joined]);
      assert.ok(replies[0].error, stop);
      assert.equal(
        replies[1].error,
        "superseded by a later end of the session",
        stop,
      );
      await client.waitFor("browser submission rejected", () =>
        client.frames
          .slice(cursor)
          .find(
            (frame) =>
              "type" in frame &&
              frame.type === "cydo/submission_rejected" &&
              frame.tid === tid &&
              frame.correlation_id === nonce,
          ),
      );
      assert.ok(
        !client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result",
          ),
      );
      await assertNoReplacement(client, tid, status, cursor);
    }
  },
);
