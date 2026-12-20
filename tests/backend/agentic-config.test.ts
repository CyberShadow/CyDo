import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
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

    async function createConfigureDraft(overrides?: { read_only: boolean }) {
      const correlation_id = crypto.randomUUID();
      client.send({
        type: "create_task",
        workspace: settings.workspace,
        project_path: settings.project_path,
        entry_point: "configure",
        agent_name: agentType,
        correlation_id,
        overrides,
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
      await client.waitFor(
        "configure task entry",
        () => client.tasks.get(created.tid)?.entryPoint === "configure",
      );
      return created.tid;
    }
    const tid = await createConfigureDraft();
    function assertUnstarted(agentName: string, draftTid = tid) {
      const task = client.tasks.get(draftTid);
      assert.ok(task);
      assert.equal(task.agentName, agentName);
      assert.equal(task.status, "pending");
      assert.equal(task.firstSubmissionAccepted, false);
      assert.equal(task.inputState, "stopped");
      assert.equal(task.alive, false);
    }
    assertUnstarted(agentType);

    function liveFile(path: string, draftTid = tid) {
      return (
        `${backend.baseURL}/_/api/live-file?` +
        new URLSearchParams({ tid: String(draftTid), path })
      );
    }
    function read(path: string) {
      return fetch(liveFile(path));
    }
    function write(
      path: string,
      body: string,
      precondition: Record<string, string>,
      draftTid = tid,
    ) {
      return fetch(liveFile(path, draftTid), {
        method: "PUT",
        headers: { Origin: new URL(backend.baseURL).origin, ...precondition },
        body,
      });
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

    const originalTag = `"sha256-${digest}"`;
    const edited = bytes
      .toString("utf8")
      .replace(`default_agent: ${agentType}`, `default_agent: ${alternate}`);
    assert.notEqual(edited, bytes.toString("utf8"));
    const saved = await write(settings.config_path, edited, {
      "If-Match": originalTag,
    });
    assert.equal(saved.status, 204, await saved.text());
    const newTag = saved.headers.get("etag");
    assert.ok(newTag);
    assert.notEqual(newTag, originalTag);
    assert.equal(await readFile(settings.config_path, "utf8"), edited);
    const reread = await read(settings.config_path);
    assert.equal(reread.status, 200);
    assert.equal(reread.headers.get("etag"), newTag);
    assert.equal(await reread.text(), edited);

    const stale = await write(settings.config_path, "stale", {
      "If-Match": originalTag,
    });
    assert.equal(stale.status, 412, await stale.text());
    assert.equal(await readFile(settings.config_path, "utf8"), edited);

    const taskTypesPath = join(settings.project_path, "task-types.yaml");
    const taskTypes = "task_types: {}\n";
    const createdFile = await write(taskTypesPath, taskTypes, {
      "If-None-Match": "*",
    });
    assert.equal(createdFile.status, 204, await createdFile.text());
    assert.equal(await readFile(taskTypesPath, "utf8"), taskTypes);

    const readOnlyTid = await createConfigureDraft({ read_only: true });
    const invalid = "ui: [\n";
    const savedInvalid = await write(settings.config_path, invalid, {
      "If-Match": newTag,
    });
    assert.equal(savedInvalid.status, 204, await savedInvalid.text());
    assert.equal(await readFile(settings.config_path, "utf8"), invalid);
    await client.waitFor("config reload notice after saving invalid YAML", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "notices_list" &&
          frame.notices.config?.description === "config.yaml was not reloaded",
      ),
    );

    const invalidTag = savedInvalid.headers.get("etag");
    assert.ok(invalidTag);
    const readOnly = await write(
      settings.config_path,
      "the read-only draft cannot write this",
      { "If-Match": invalidTag },
      readOnlyTid,
    );
    assert.equal(readOnly.status, 422);
    assert.equal(await readFile(settings.config_path, "utf8"), invalid);
    assert.match(await readOnly.text(), /is read-only in this task's sandbox/);

    assertUnstarted(alternate);
    assertUnstarted(agentType, readOnlyTid);
  },
);
