import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";

const workspace = "/tmp/cydo-test-workspace";
const initialModel = "gpt-6.2-sol";
const backendLog = "/tmp/cydo-codex-model-backend.log";

async function createDraft(client: HarnessClient, modelClass: string) {
  const tid = await client.createDraftTask(
    "codex",
    "Codex model reporting",
    "local",
    workspace,
  );
  const { error } = await client.setTaskOverrides(tid, {
    model_class: modelClass,
  });
  assert.equal(error, undefined);
  return tid;
}

// Codex resolves an omitted thread/start model from its own profile.
harnessTest(
  "reports the model from thread start",
  {
    only: ["codex"],
    because: "Checks the model in the Codex app-server thread/start response",
    backendLogPath: backendLog,
    cydoConfig: `default_agent: codex
log_level: trace
workspaces:
  local:
    root: ${workspace}
`,
  },
  async ({ client }) => {
    const codexHome = process.env.CODEX_HOME;
    assert.ok(codexHome, "the harness must share the backend's CODEX_HOME");
    const configPath = join(codexHome, "config.toml");
    const config = readFileSync(configPath, "utf8");
    assert.match(config, /^model = ".*"$/m);
    writeFileSync(
      configPath,
      config.replace(/^model = ".*"$/m, `model = "${initialModel}"`),
    );

    const tid = await createDraft(client, "");
    writeFileSync(backendLog, "");
    client.sendMessage(tid, "hello");
    const session = await client.waitFor(
      "Codex session information",
      () => client.tasks.get(tid)?.sessionInfo ?? undefined,
    );

    // Match the native response to this task's thread to exclude other RPCs.
    const response = await client.waitFor("Codex thread/start response", () => {
      for (const [, json] of readFileSync(backendLog, "utf8").matchAll(
        /\[codex\] < (\{[^\n]*\})$/gm,
      )) {
        const { result } = JSON.parse(json!);
        if (result?.thread?.id === session.sessionId && "model" in result)
          return result;
      }
    });
    const requests = readFileSync(backendLog, "utf8").matchAll(
      /\[codex\] > (\{[^\n]*\})$/gm,
    );
    const start = Array.from(requests, ([, json]) => JSON.parse(json!)).find(
      ({ method }) => method === "thread/start",
    );
    assert.ok(start);
    assert.ok(!("model" in start.params), "thread/start must omit the model");
    assert.equal(response.model, initialModel);
    assert.equal(session.model, response.model);
  },
);

// Codex emits model/rerouted when the mock response reports a different model.
harnessTest(
  "updates the session model after a reroute",
  {
    only: ["codex"],
    because: "Exercises Codex's model/rerouted app-server notification",
  },
  async ({ client }) => {
    const tid = await createDraft(client, initialModel);
    client.sendMessage(tid, "hello");
    await client.waitForTurnIdle(
      tid,
      undefined,
      (task) =>
        Boolean(task.sessionInfo) &&
        client.frames.some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            !frame.event.is_error,
        ),
    );
    assert.equal(client.tasks.get(tid)?.sessionInfo?.model, initialModel);

    const cursor = client.frames.length;
    client.sendMessage(tid, "codex-model-reroute-probe");
    await client.waitForTurnIdle(tid, undefined, () =>
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            !frame.event.is_error,
        ),
    );
    assert.equal(client.tasks.get(tid)?.sessionInfo?.model, "gpt-5.6-terra");

    const capturePath = process.env.MOCK_OPENAI_CAPTURE;
    assert.ok(capturePath, "the harness must capture Codex's upstream requests");
    const nextPrompt = "codex model after reroute";
    const nextCursor = client.frames.length;
    client.sendMessage(tid, nextPrompt);
    await client.waitForTurnIdle(tid, undefined, () =>
      client.frames
        .slice(nextCursor)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            !frame.event.is_error,
        ),
    );
    const requests = readFileSync(capturePath, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as { userText: string; model: string });
    assert.equal(
      requests.find(({ userText }) => userText === nextPrompt)?.model,
      initialModel,
    );
    assert.equal(client.tasks.get(tid)?.sessionInfo?.model, initialModel);
  },
);
