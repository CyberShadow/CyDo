import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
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
    content: [],
    correlation_id,
  });
  return client.waitForOne("draft creation receipt", () =>
    client.frames
      .filter(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_created" ||
            frame.type === "cydo/submission_rejected"),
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
    return task?.entryPoint === entryPoint ? task : undefined;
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
    assert.equal(result.type, "cydo/submission_rejected");
    assert.equal(result.kind, "validation");
    assert.equal(result.error_field, "agent");
    assert.match(result.reason, new RegExp(entryAgentPolicyAlternate));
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
      return task?.entryPoint === "agentic" ? task : undefined;
    });
    assert.equal(updated.agentName, entryAgentPolicyAlternate);
  },
);
