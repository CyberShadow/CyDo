import assert from "node:assert/strict";
import { HarnessClient } from "../../web/src/headless/client";
import {
  entryAgentPolicyAlternate,
  entryAgentPolicyConfig,
} from "../lib/config";
import { harnessTest } from "../lib/harness";

const options = { cydoConfig: entryAgentPolicyConfig };

function requestDraft(
  client: HarnessClient,
  entryPoint: string,
  agentName?: string,
) {
  const correlation_id = crypto.randomUUID();
  // Exercise the browser draft request through the existing harness connection.
  client["send"]({
    type: "create_task",
    workspace: "local",
    project_path: "/tmp/cydo-test-workspace",
    entry_point: entryPoint,
    agent_name: agentName,
    correlation_id,
  });
  return client.waitForOne("draft creation receipt", () =>
    client.frames
      .filter(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_created" || frame.type === "task_write_result"),
      )
      .filter((frame) => frame.correlation_id === correlation_id),
  );
}

async function createDraft(
  client: HarnessClient,
  entryPoint: string,
  agentName?: string,
) {
  const result = await requestDraft(client, entryPoint, agentName);
  assert.equal(result.type, "task_created", JSON.stringify(result));
  return client.waitFor("created draft metadata", () => {
    const task = client.tasks.get(result.tid);
    return task?.detailsLoaded && task.entryPoint === entryPoint
      ? task
      : undefined;
  });
}

harnessTest(
  "browser draft without an agent uses the task type default",
  options,
  async ({ client }) => {
    const draft = await createDraft(client, "agentic");
    assert.equal(draft.agentName, entryAgentPolicyAlternate);
  },
);

harnessTest(
  "browser draft accepts an explicit allowed agent over the task type default",
  options,
  async ({ client, agentType }) => {
    const draft = await createDraft(client, "agentic", agentType);
    assert.equal(draft.agentName, agentType);
  },
);

harnessTest(
  "browser draft rejects a disallowed agent with an agent field error",
  options,
  async ({ client }) => {
    const result = await requestDraft(
      client,
      "blank",
      entryAgentPolicyAlternate,
    );
    assert.equal(result.type, "task_write_result");
    assert.equal(result.tid, -1);
    assert.equal(result.error_field, "agent");
    assert.match(result.error ?? "", new RegExp(entryAgentPolicyAlternate));
  },
);

harnessTest(
  "top-level task creation without an entry point closes its connection",
  options,
  async ({ client }) => {
    const malformedClient = new HarnessClient();
    try {
      await malformedClient.waitForTaskList();
      const correlation_id = crypto.randomUUID();
      malformedClient.send({
        type: "create_task",
        workspace: "local",
        project_path: "/tmp/cydo-test-workspace",
        correlation_id,
      });
      await client.waitFor(
        "malformed client's connection closes",
        () => !malformedClient.connected,
      );
      assert.ok(
        !malformedClient.frames.some(
          (frame) =>
            "correlation_id" in frame &&
            frame.correlation_id === correlation_id,
        ),
      );
      await createDraft(client, "blank");
    } finally {
      malformedClient.close();
    }
  },
);

harnessTest(
  "changing the entry point of a defaulted draft switches agents and returns a notice",
  options,
  async ({ client, agentType }) => {
    const draft = await createDraft(client, "blank");
    assert.equal(draft.agentName, agentType);
    assert.ok(draft.tid !== null);
    const correlation_id = crypto.randomUUID();
    client["send"]({
      type: "set_entry_point",
      tid: draft.tid,
      entry_point: "agentic",
      correlation_id,
    });
    const result = await client.waitForOne("entry point write receipt", () =>
      client.frames
        .filter(
          (frame) => "type" in frame && frame.type === "task_write_result",
        )
        .filter((frame) => frame.correlation_id === correlation_id),
    );
    assert.equal(result.tid, draft.tid);
    assert.equal(result.error, undefined);
    assert.match(result.notice ?? "", /Agent switched to review-agent/);

    const updated = await client.waitFor("updated draft metadata", () => {
      const task = client.tasks.get(result.tid);
      return task?.detailsLoaded && task.entryPoint === "agentic"
        ? task
        : undefined;
    });
    assert.equal(updated.agentName, entryAgentPolicyAlternate);
  },
);

harnessTest(
  "draft selection publishes the final entry point, agent and effort in one update before the receipt",
  options,
  async ({ client }) => {
    const draft = await createDraft(client, "blank");
    const tid = draft.tid;
    assert.ok(tid !== null);
    const correlation_id = crypto.randomUUID();
    const start = client.frames.length;
    client["send"]({
      type: "set_draft_selection",
      tid,
      correlation_id,
      entry_point: "agentic",
      agent_name: entryAgentPolicyAlternate,
      selection_overrides: { effort: "high" },
    });

    const receipt = await client.waitForOne("draft selection receipt", () =>
      client.frames
        .slice(start)
        .filter(
          (frame) => "type" in frame && frame.type === "task_write_result",
        )
        .filter((frame) => frame.correlation_id === correlation_id),
    );
    assert.equal(receipt.tid, tid);
    assert.equal(receipt.error, undefined);
    assert.equal(receipt.notice, undefined);
    const end = client.frames.indexOf(receipt, start);
    const updates = client.frames
      .slice(start, end)
      .filter(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated"),
      )
      .filter((frame) => frame.task.tid === tid);
    assert.equal(updates.length, 1);
    const snapshot = updates[0]!.task;
    assert.equal(snapshot.entry_point, "agentic");
    assert.equal(snapshot.agent_name, entryAgentPolicyAlternate);
    assert.deepEqual(snapshot.overrides, { effort: "high" });

    await client.waitFor("final draft selection", () => {
      const task = client.tasks.get(tid);
      return (
        task?.detailsLoaded &&
        task.entryPoint === "agentic" &&
        task.agentName === entryAgentPolicyAlternate &&
        task.overrides?.effort === "high"
      );
    });
  },
);
