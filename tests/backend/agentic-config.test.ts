import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { withTestAgentEnvironment } from "../lib/config";
import { harnessTest } from "../lib/harness";

const alternate = "settings-alternate";

function settingsConfig(driver: string) {
  return `# Fixture comment that must survive the live-file read.
default_agent: ${driver}
agents:
  ${driver}: {driver: ${driver}}
  ${alternate}: {driver: ${driver}}
workspaces: {}
ui: {agentic_config: true}
`;
}

harnessTest(
  "an unstarted configure draft can read configuration and change agents",
  { cydoConfig: settingsConfig },
  async ({ client, agentType, backend }) => {
    const status = await client.waitFor("settings workspace", () =>
      client.frames.find(
        (frame) => "type" in frame && frame.type === "server_status",
      ),
    );
    const settings = status.ui.agentic_config;
    assert.equal(settings.enabled, true);
    assert.equal(settings.workspace, "cydo-config");

    const correlation_id = crypto.randomUUID();
    client.send({
      type: "create_task",
      workspace: settings.workspace,
      project_path: settings.project_path,
      entry_point: "configure",
      agent_name: agentType,
      correlation_id,
    });
    const created = await client.waitFor("configure draft receipt", () =>
      client.frames
        .filter(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_created" ||
              frame.type === "task_write_result"),
        )
        .find((frame) => frame.correlation_id === correlation_id),
    );
    assert.equal(created.type, "task_created", JSON.stringify(created));
    const { tid } = created;
    await client.waitFor(
      "configure task entry",
      () => client.tasks.get(tid)?.entryPoint === "configure",
    );
    function assertUnstarted(agentName: string) {
      const task = client.tasks.get(tid);
      assert.ok(task);
      assert.equal(task.agentName, agentName);
      assert.equal(task.status, "pending");
      assert.equal(task.firstSubmissionAccepted, false);
      assert.equal(task.inputState, "stopped");
      assert.equal(task.alive, false);
    }
    assertUnstarted(agentType);

    function read(path: string) {
      return fetch(
        `${backend.baseURL}/_/api/live-file?` +
          new URLSearchParams({ tid: String(tid), path }),
      );
    }
    const config = await read(settings.config_path);
    assert.equal(config.status, 200);
    const bytes = Buffer.from(await config.arrayBuffer());
    assert.deepEqual(
      bytes,
      Buffer.from(withTestAgentEnvironment(settingsConfig(agentType))),
    );
    const digest = createHash("sha256").update(bytes).digest("hex");
    assert.equal(config.headers.get("etag"), `"sha256-${digest}"`);
    assertUnstarted(agentType);

    const missing = await read(join(settings.project_path, "task-types.yaml"));
    assert.equal(missing.status, 404);
    assert.equal(await missing.text(), "File does not exist");

    const retarget = client.setAgentName(tid, alternate);
    const receipt = await client.waitFor("retarget write receipt", () =>
      client.frames
        .filter(
          (frame) => "type" in frame && frame.type === "task_write_result",
        )
        .find((frame) => frame.correlation_id === retarget),
    );
    assert.equal(receipt.tid, tid);
    assert.equal(receipt.error, undefined);
    await client.waitFor(
      "retargeted configure task entry",
      () => client.tasks.get(tid)?.agentName === alternate,
    );
    assertUnstarted(alternate);
  },
);
