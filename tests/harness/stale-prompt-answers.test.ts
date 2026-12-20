import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";

const workspace = "/tmp/cydo-test-workspace";

function correlatedFrames(client: HarnessClient, correlationId: string) {
  return client.rawFrames.filter(
    (frame) =>
      typeof frame === "object" &&
      frame !== null &&
      "correlation_id" in frame &&
      frame.correlation_id === correlationId,
  );
}

async function expectAnswerResult(
  client: HarnessClient,
  peer: HarnessClient,
  tid: number,
  correlationId: string,
  error?: string,
) {
  const expected = {
    type: "task_write_result",
    tid,
    correlation_id: correlationId,
    ...(error === undefined ? {} : { error }),
  };
  const reply = await client.waitForOne("correlated prompt answer result", () =>
    correlatedFrames(client, correlationId),
  );
  assert.deepEqual(reply, expected);

  // A reply on each socket bounds the duplicate and broadcast assertions.
  await Promise.all([
    client.requestTaskTypes("local", workspace),
    peer.requestTaskTypes("local", workspace),
  ]);
  assert.deepEqual(correlatedFrames(client, correlationId), [expected]);
  assert.deepEqual(correlatedFrames(peer, correlationId), []);
}

harnessTest(
  "settles an obsolete AskUserQuestion answer",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "call askuserquestion-multi Which regions?",
    );
    await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );

    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const pending = await peer.waitFor(
        "peer receives AskUserQuestion",
        () => peer.tasks.get(tid)?.pendingAskUser ?? undefined,
      );
      const answers = [{ selectedOptions: ["East"] }];
      const answer = client.answerAskUserQuestion(tid, answers);
      await expectAnswerResult(client, peer, tid, answer);
      await Promise.all([
        client.waitForTurnIdle(tid, (task) => task.pendingAskUser === null),
        peer.waitForTurnIdle(tid, (task) => task.pendingAskUser === null),
      ]);

      const correlation_id = crypto.randomUUID();
      peer.send({
        type: "ask_user_response",
        tid,
        tool_use_id: pending.toolUseId,
        correlation_id,
        content: JSON.stringify({ answers }),
      });
      await expectAnswerResult(
        peer,
        client,
        tid,
        correlation_id,
        "Question is no longer active",
      );
      assert.equal(peer.tasks.get(tid)?.isProcessing, false);
    } finally {
      peer.close();
    }
  },
);

// Claude supplies a live can_use_tool request.
harnessTest(
  "settles an obsolete permission answer",
  {
    only: ["claude"],
    because: "Claude supplies a live can_use_tool request",
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: ${workspace}
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  claude: {driver: claude}
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'reply with "warmup"');
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === "warmup",
      ),
    );
    client.sendMessage(tid, "run command echo allowed > stale-permission.txt");
    await client.waitFor(
      "pending Bash permission",
      () => client.tasks.get(tid)?.pendingPermission ?? undefined,
    );

    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const pending = await peer.waitFor(
        "peer receives Bash permission",
        () => peer.tasks.get(tid)?.pendingPermission ?? undefined,
      );
      const content = JSON.stringify({ behavior: "allow" });
      const answer = client.answerPermission(tid, content);
      await expectAnswerResult(client, peer, tid, answer);
      await Promise.all(
        [client, peer].map((socket) =>
          socket.waitFor(
            "permission cleared",
            () => socket.tasks.get(tid)?.pendingPermission === null,
          ),
        ),
      );

      const correlation_id = crypto.randomUUID();
      peer.send({
        type: "permission_prompt_response",
        tid,
        tool_use_id: pending.toolUseId,
        correlation_id,
        content,
      });
      await expectAnswerResult(
        peer,
        client,
        tid,
        correlation_id,
        "Permission prompt is no longer active",
      );
    } finally {
      peer.close();
    }
  },
);
