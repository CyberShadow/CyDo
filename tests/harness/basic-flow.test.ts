import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";

function assistantSaid(client: HarnessClient, tid: number, text: string) {
  return [...(client.tasks.get(tid)?.blocks.values() ?? [])].some(
    (block) => block.type === "text" && block.text.trim() === text,
  );
}

async function finishTurn(client: HarnessClient, tid: number) {
  await client.waitFor("turn/result", () =>
    client.tasks
      .get(tid)
      ?.messages.some((message) => message.type === "result"),
  );
}

harnessTest("basic message and response", {}, async ({ client, agentType }) => {
  const tid = await client.createTask(agentType, 'Please reply with "OK"');
  await client.waitFor("assistant OK", () => assistantSaid(client, tid, "OK"));
  await finishTurn(client, tid);
  assert.ok(
    client.tasks.get(tid)?.messages.some((message) => message.type === "user"),
  );
});

harnessTest("tool call flow", {}, async ({ client, agentType }) => {
  const tid = await client.createTask(
    agentType,
    "Please run command echo hello-from-test | base64",
  );
  await client.waitFor("assistant Done.", () =>
    assistantSaid(client, tid, "Done."),
  );
  await finishTurn(client, tid);
  const name = agentType === "codex" ? "commandExecution" : "Bash";
  const tool = [...client.tasks.get(tid)!.blocks.values()].find(
    (block) => block.type === "tool_use" && block.name === name,
  );
  assert.ok(tool, `Missing ${name} tool use`);
  assert.match(JSON.stringify(tool.input), /echo hello-from-test/);
  assert.match(
    JSON.stringify([tool.output, tool.result]),
    /aGVsbG8tZnJvbS10ZXN0/,
  );
});
