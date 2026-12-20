import assert from "node:assert/strict";
import {
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";

const because =
  "Antigravity is the only driver that reports a native conversation title";

const traceConfig = `default_agent: agy
log_level: trace
suggestions: false
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;

function waitForReply(client: HarnessClient, tid: number, reply: string) {
  return client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

function titleUpdatesFor(client: HarnessClient, tid: number): string[] {
  return client.frames
    .filter(
      (
        frame,
      ): frame is Extract<
        (typeof client.frames)[number],
        { type: "title_update" }
      > => "type" in frame && frame.type === "title_update" && frame.tid === tid,
    )
    .map((frame) => frame.title);
}

function countSessionInfoUpdates(logPath: string, tid: number): number {
  const prefix = `[agy-${tid}] < `;
  return readBackendLog(logPath)
    .split("\n")
    .filter((line) => line.includes(prefix))
    .map((line) => JSON.parse(line.slice(line.indexOf(prefix) + prefix.length)))
    .filter(
      (rpc) =>
        rpc.method === "session/update" &&
        rpc.params?.update?.sessionUpdate === "session_info_update",
    ).length;
}

async function waitForSessionInfoUpdates(
  client: HarnessClient,
  logPath: string,
  tid: number,
  count: number,
) {
  await client.waitFor(
    `${count} session_info_update frame(s) for task ${tid}`,
    () => countSessionInfoUpdates(logPath, tid) >= count,
  );
  // WebSocket round trip ensures any resulting title_update has been delivered.
  return client.reloadHistory(tid);
}

const defaultLog = "/tmp/agy-native-titles-default.log";
// Antigravity only: tests native title adoption and replay non-overwrite.
harnessTest(
  "agy adopts its native title without a title one-shot, and replays never overwrite titles",
  {
    only: ["agy"],
    because,
    backendLogPath: defaultLog,
    cydoConfig: traceConfig,
  },
  async ({ client, agentType, backend }) => {
    const prompt = 'Please reply with "native-default"';
    const tid = await client.createTask(agentType, prompt);
    await waitForReply(client, tid, "native-default");
    const history = await waitForSessionInfoUpdates(client, defaultLog, tid, 1);

    assert.deepEqual(titleUpdatesFor(client, tid), [
      prompt,
      "Native: native-default",
    ]);
    assert.equal(client.tasks.get(tid)?.title, "Native: native-default");
    assert.doesNotMatch(
      readFileSync(defaultLog, "utf8"),
      /agent process spawned: agy-oneshot/,
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "session/summary",
      ),
      "live and replayed frames must not contain session/summary",
    );
    assert.ok(
      !history.messages.some((message) => message.type === "summary"),
      "reloaded history must not contain a summary row",
    );

    const renameResult = await client.setTaskTitle(tid, "Renamed");
    assert.equal(renameResult.error, undefined);
    assert.equal(client.tasks.get(tid)?.title, "Renamed");

    client.disconnect();
    await backend.stop();
    await backend.start();
    await client.reconnect();
    await client.reloadHistory(tid);

    client.sendMessage(tid, 'Please reply with "after-restart"');
    await waitForReply(client, tid, "after-restart");
    await waitForSessionInfoUpdates(client, defaultLog, tid, 2);
    assert.equal(client.tasks.get(tid)?.title, "Renamed");

    client.disconnect();
    await client.reconnect();
    assert.equal(client.tasks.get(tid)?.title, "Renamed");
  },
);

const manualLog = "/tmp/agy-native-titles-manual.log";
// Antigravity only: tests manual title override while native title is pending.
harnessTest(
  "a manual title set while the native title is pending wins",
  {
    only: ["agy"],
    because,
    backendLogPath: manualLog,
    cydoConfig: traceConfig,
  },
  async ({ client, agentType }) => {
    const releasePath = "/tmp/cydo-test-workspace/agy-native-title.release";
    rmSync(releasePath, { force: true });
    try {
      const prompt = 'Please reply with "held-title" hold native title';
      const tid = await client.createTask(agentType, prompt);
      await client.waitFor(
        "provisional title_update",
        () => titleUpdatesFor(client, tid).length >= 1,
      );

      const result = await client.setTaskTitle(tid, "Manual Title");
      assert.equal(result.error, undefined);
      writeFileSync(releasePath, "release\n");

      await waitForReply(client, tid, "held-title");
      await waitForSessionInfoUpdates(client, manualLog, tid, 1);

      assert.equal(client.tasks.get(tid)?.title, "Manual Title");
      assert.ok(
        !titleUpdatesFor(client, tid).includes("Native: held-title"),
        "native title must not overwrite manual title",
      );
      assert.doesNotMatch(
        readFileSync(manualLog, "utf8"),
        /agent process spawned: agy-oneshot/,
      );
    } finally {
      rmSync(releasePath, { force: true });
    }
  },
);

const perAgentLog = "/tmp/agy-native-titles-per-agent.log";
// Antigravity only: tests per-agent native_titles opt-out overriding global default.
harnessTest(
  "a per-agent native_titles: false keeps CyDo's generated title",
  {
    only: ["agy"],
    because,
    backendLogPath: perAgentLog,
    cydoConfig: `${traceConfig}agents:
  agy:
    driver: agy
    native_titles: false
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "per-agent"',
    );
    await waitForReply(client, tid, "per-agent");
    await client.waitFor(
      "one-shot title completes",
      () => client.tasks.get(tid)?.title === "per-agent",
    );
    await client.waitFor("agy-oneshot spawn logged", () =>
      /agent process spawned: agy-oneshot/.test(readBackendLog(perAgentLog)),
    );
    await waitForSessionInfoUpdates(client, perAgentLog, tid, 1);
    assert.equal(client.tasks.get(tid)?.title, "per-agent");
  },
);

const emptyTemplateLog = "/tmp/agy-native-titles-empty-template.log";
// Antigravity only: tests empty generate-title.md disabling native title adoption.
harnessTest(
  "an empty generate-title prompt disables native titles",
  {
    only: ["agy"],
    because,
    backendLogPath: emptyTemplateLog,
    cydoConfig: traceConfig,
  },
  async ({ client, agentType }) => {
    const promptPath =
      "/tmp/playwright-home/.config/cydo/defs/prompts/generate-title.md";
    mkdirSync(dirname(promptPath), { recursive: true });
    writeFileSync(promptPath, "");
    try {
      const prompt = 'Please reply with "empty-template"';
      const tid = await client.createTask(agentType, prompt);
      await waitForReply(client, tid, "empty-template");
      await waitForSessionInfoUpdates(client, emptyTemplateLog, tid, 1);

      assert.deepEqual(titleUpdatesFor(client, tid), [prompt]);
      assert.equal(client.tasks.get(tid)?.title, prompt);
      assert.doesNotMatch(
        readFileSync(emptyTemplateLog, "utf8"),
        /agent process spawned: agy-oneshot/,
      );
    } finally {
      rmSync(promptPath, { force: true });
    }
  },
);
