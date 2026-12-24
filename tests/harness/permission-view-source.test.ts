import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import type { ItemPermissionEvent } from "../../web/src/protocol";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";

function options(promptTimeout: number) {
  return {
    only: ["claude"] as ["claude"],
    because: "Claude's permission control requests are the raw source",
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: ${promptTimeout}}
agents:
  claude: {driver: claude}
`,
  };
}

interface ControlRequest {
  type: string;
  request_id: string;
  request: {
    subtype: string;
    tool_use_id: string;
    decision_reason_type?: string;
    decision_reason?: string;
  };
}

interface ControlResponse {
  type: string;
  response: {
    subtype: string;
    request_id: string;
    response: {
      behavior?: string;
      message?: string;
      hookSpecificOutput?: { permissionDecision: string };
    };
  };
}

/** Wait for the call's result, then fetch the source of each permission stage
 *  its message references, as View source does. */
async function permissionSources(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  toolUseId: string,
) {
  await client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.itemId === toolUseId && block.result !== undefined,
    ),
  );
  const task = client.tasks.get(tid)!;
  const [blockKey] = [...task.blocks].find(
    ([, block]) => block.itemId === toolUseId,
  )!;
  const message = task.messages.find((candidate) =>
    candidate.blockIds?.includes(blockKey),
  );
  assert.ok(Array.isArray(message?.rawSource) && Array.isArray(message.seq));
  const events = message.rawSource as ItemPermissionEvent[];
  const seqs = message.seq;
  assert.equal(events.length, seqs.length);

  const sources = async (stage: ItemPermissionEvent["stage"]) =>
    Promise.all(
      events.flatMap((event, i) =>
        event.type === "item/permission" &&
        event.item_id === toolUseId &&
        event.stage === stage
          ? [rawSource(backend, tid, seqs[i]!)]
          : [],
      ),
    );

  const asked = (await sources("asked")) as ControlRequest[];
  assert.equal(asked.length, 1);
  const request = asked[0]!;
  assert.equal(request.type, "control_request");
  assert.equal(request.request.subtype, "can_use_tool");
  assert.equal(request.request.tool_use_id, toolUseId);
  assert.equal(request.request.decision_reason_type, "hook");
  assert.equal(
    request.request.decision_reason,
    "The CyDo permission policy asks a person",
  );

  // CyDo answers both the policy hook callback and the permission request.
  const answered = (await sources("answered")) as ControlResponse[];
  assert.equal(answered.length, 2);
  for (const source of answered) {
    assert.equal(source.type, "control_response");
    assert.equal(source.response.subtype, "success");
  }
  const decision = answered.find(
    (source) => source.response.request_id === request.request_id,
  );
  const hook = answered.find((source) => source !== decision);
  assert.equal(
    hook?.response.response.hookSpecificOutput?.permissionDecision,
    "ask",
  );
  assert.ok(decision);
  return decision.response.response;
}

async function pendingCommand(client: HarnessClient) {
  const tid = await client.createTask(
    "claude",
    "run command echo source > permission-source.txt",
  );
  const prompt = await client.waitFor(
    "Claude's pending Bash permission",
    () => client.tasks.get(tid)?.pendingPermission ?? undefined,
  );
  return { tid, toolUseId: prompt.toolUseId };
}

// Claude-only: the sources are Claude's permission control messages.
harnessTest(
  "shows the control messages of an answered permission prompt as its source",
  options(3600),
  async ({ client, backend }) => {
    const { tid, toolUseId } = await pendingCommand(client);
    client.answerPermission(tid, JSON.stringify({ behavior: "allow" }));
    const decision = await permissionSources(client, backend, tid, toolUseId);
    assert.equal(decision.behavior, "allow");
  },
);

// Claude-only: the sources are Claude's permission control messages.
harnessTest(
  "shows the control messages of an expired permission prompt as its source",
  options(1),
  async ({ client, backend }) => {
    const tid = await client.createTask(
      "claude",
      "run command echo source > permission-source.txt",
    );
    // The prompt may expire before the client looks, so find the call itself.
    const call = await client.waitFor("Claude's Bash call", () =>
      [...(client.tasks.get(tid)?.blocks.values() ?? [])].find(
        (block) => block.type === "tool_use",
      ),
    );
    const decision = await permissionSources(client, backend, tid, call.itemId);
    assert.equal(decision.behavior, "deny");
    assert.match(
      decision.message!,
      /nobody answered the permission prompt within 1 sec/,
    );
  },
);
