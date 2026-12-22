import { admits } from "../../web/src/taskProjections";
import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { commandResults, harnessTest } from "../lib/harness";

const marker = "codex-approval-marker";
const command = `printf ${marker}`;
const runCommand = `run command ${command}`;

function options(
  mode: "untrusted" | "on_request",
  policy?: "ask",
  model = "gpt-5.5"
) {
  return {
    only: ["codex"] as ["codex"],
    because: "Exercises Codex app-server approval requests and decisions",
    cydoConfig: `
default_agent: codex
permissions:
  approval_policy: ${mode}
  ${policy ? `policy: ${policy}` : ""}
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: ${model}
`,
  };
}

function prompts(client: HarnessClient, cursor = 0) {
  return client.frames
    .slice(cursor)
    .flatMap((frame) =>
      "type" in frame && frame.type === "permission_prompt" ? [frame] : []
    );
}

async function pendingPrompt(client: HarnessClient, tid: number) {
  const prompt = await client.waitFor("Codex permission request", () =>
    prompts(client).find((frame) => frame.tid === tid && frame.tool_use_id)
  );
  assert.ok(prompt.tool_use_id);
  return { ...prompt, tool_use_id: prompt.tool_use_id };
}

function answer(
  client: HarnessClient,
  prompt: Awaited<ReturnType<typeof pendingPrompt>>,
  behavior: "allow" | "allow_for_session" | "deny"
) {
  client.send({
    type: "permission_prompt_response",
    correlation_id: crypto.randomUUID(),
    tid: prompt.tid,
    tool_use_id: prompt.tool_use_id,
    content: JSON.stringify({ behavior }),
  });
}

function waitForResult(client: HarnessClient, tid: number, cursor = 0) {
  return client.waitFor("Codex turn result", () =>
    client.frames
      .slice(cursor)
      .flatMap((frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "turn/result"
          ? [frame.event]
          : []
      )
      .at(-1)
  );
}

function assertCleared(client: HarnessClient, tid: number, itemId: string) {
  assert.deepEqual(
    prompts(client).map(({ tid, tool_use_id }) => [tid, tool_use_id]),
    [
      [tid, itemId],
      [tid, null],
    ]
  );
  assert.equal(client.tasks.get(tid)?.pendingPermission, null);
}

// Codex emits a command approval before executing the command.
harnessTest(
  "allows a prompted Codex command",
  options("untrusted", "ask"),
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, runCommand, "blank");
    const prompt = await pendingPrompt(client, tid);
    const block = await client.waitForOne("prompted command", () =>
      client.toolBlocks(tid, "codex/commandExecution")
    );
    assert.equal(prompt.tool_name, "commandExecution");
    assert.equal(prompt.tool_use_id, block.itemId);
    assert.equal(prompt.input.command, command);
    assert.equal(block.permission, "asked");
    await client.waitFor(
      "permission needs attention",
      () => client.tasks.get(tid)?.needsAttention
    );
    assert.deepEqual(commandResults(client, tid, command), []);

    const cursor = client.frames.length;
    answer(client, prompt, "allow");
    await client.waitFor("permission attention clears", () =>
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            (frame.task.needsAttention ?? false) === false
        )
    );
    await client.waitForTurnIdle(tid, () =>
      commandResults(client, tid, command).includes(marker)
    );
    assertCleared(client, tid, block.itemId);
  }
);

// Codex caches session approvals for matching commands.
harnessTest(
  "reuses a Codex session approval on the next turn",
  options("untrusted", "ask"),
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, runCommand, "blank");
    const prompt = await pendingPrompt(client, tid);
    assert.equal(prompt.input.command, command);
    assert.equal(prompt.allow_for_session, true);
    assert.equal(prompt.deny_reason, false);

    answer(client, prompt, "allow_for_session");
    assert.equal((await waitForResult(client, tid)).is_error, false);
    await client.waitForTurnIdle(tid, () =>
      commandResults(client, tid, command).includes(marker),
    );
    assertCleared(client, tid, prompt.tool_use_id);

    const cursor = client.frames.length;
    client.sendMessage(tid, runCommand);
    const outcome = await client.waitFor(
      "repeated command result or prompt",
      () =>
        prompts(client, cursor)[0] ??
        client.frames
          .slice(cursor)
          .find(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result",
          ),
    );
    assert.ok(
      "event" in outcome,
      "The repeated command requested approval again",
    );
    assert.equal((await waitForResult(client, tid, cursor)).is_error, false);
    await client.waitForTurnIdle(
      tid,
      () =>
        commandResults(client, tid, command).filter(
          (output) => output === marker,
        ).length === 2,
    );
    assert.deepEqual(prompts(client, cursor), []);
  },
);

// Codex native children issue their own app-server approval requests.
harnessTest(
  "asks once for a Codex child's command permission in the child task",
  options("untrusted", "ask", "codex-mini-latest"),
  async ({ client, agentType }) => {
    const ownerTid = await client.createTask(
      agentType,
      `spawn child then wait ${runCommand}`,
      "blank"
    );
    const child = await client.waitForOne("owner's Codex child task", () =>
      [...client.tasks.values()].filter(
        (task) =>
          task.parentTid === ownerTid && task.resourceKind === "codex_thread"
      )
    );
    const childTid = child.tid;
    assert.ok(childTid !== null);
    const prompt = await client.waitForOne("child command permission", () =>
      prompts(client)
    );
    assert.equal(prompt.tid, childTid);
    const block = await client.waitForOne("child command", () =>
      client.toolBlocks(childTid, "codex/commandExecution")
    );
    assert.equal(prompt.tool_use_id, block.itemId);
    assert.equal(prompt.input.command, command);
    await client.waitFor("child needs a permission decision", () => {
      const task = client.tasks.get(childTid);
      return (
        task?.needsAttention &&
        admits(task, "respond") &&
        task.pendingPermission?.toolUseId === block.itemId
      );
    });
    assert.ok(!client.tasks.get(ownerTid)?.pendingPermission);
    assert.deepEqual(commandResults(client, childTid, command), []);

    answer(client, { ...prompt, tool_use_id: block.itemId }, "allow");
    await client.waitFor("child command output", () =>
      commandResults(client, childTid, command).includes(marker)
    );
    assert.equal((await waitForResult(client, ownerTid)).is_error, false);
    await client.waitForTurnIdle(
      ownerTid,
      (task) =>
        task.alive &&
        client
          .toolBlocks(ownerTid, "codex/wait")
          .some(({ completed, result }) => completed && result && !result.isError)
    );
    assertCleared(client, childTid, block.itemId);
  }
);

// Codex reports a declined command and completes the turn.
harnessTest(
  "denies a prompted Codex command",
  options("untrusted", "ask"),
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, runCommand, "blank");
    const prompt = await pendingPrompt(client, tid);
    answer(client, prompt, "deny");
    assert.equal((await waitForResult(client, tid)).is_error, false);
    await client.waitForTurnIdle(
      tid,
      (task) => admits(task, "send")
    );
    const [block] = client.toolBlocks(tid, "codex/commandExecution");
    assert.ok(block?.completed);
    assert.equal(
      (block.result?.toolResult as { status?: string } | undefined)?.status,
      "declined"
    );
    assert.ok(!block.output);
    assertCleared(client, tid, prompt.tool_use_id);
  }
);

// Codex supplies the patch diff on the started fileChange item.
harnessTest(
  "allows and denies prompted Codex patches",
  options("untrusted", "ask"),
  async ({ client, agentType, backend }) => {
    const relative = "tmp/codex-fileviewer-create.txt";
    const path = join(backend.wsDir, relative);
    for (const behavior of ["deny", "allow"] as const) {
      const cursor = client.frames.length;
      const tid = await client.createTask(
        agentType,
        "codex filechange create fixture",
        "blank"
      );
      const prompt = await pendingPrompt(client, tid);
      assert.equal(prompt.tool_name, "fileChange");
      const changes = prompt.input.changes as { path: string; diff: string }[];
      assert.equal(changes.length, 1);
      assert.ok(changes[0]!.path.endsWith(relative));
      assert.equal(changes[0]!.diff, "hello from create fixture\n");
      assert.equal(existsSync(path), false);

      answer(client, prompt, behavior);
      assert.equal((await waitForResult(client, tid, cursor)).is_error, false);
      await client.waitForTurnIdle(tid, (task) => !task.pendingPermission);
      if (behavior === "allow")
        assert.equal(readFileSync(path, "utf8"), "hello from create fixture\n");
      else assert.equal(existsSync(path), false);
    }
  }
);

// Codex untrusted requests use the default policy for ordinary commands.
harnessTest(
  "allows an untrusted Codex command by default",
  options("untrusted"),
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, runCommand, "blank");
    await client.waitForTurnIdle(tid, () =>
      commandResults(client, tid, command).includes(marker)
    );
    assert.deepEqual(prompts(client), []);
  }
);

// Codex must route on-request approvals to CyDo despite the profile's reviewer.
harnessTest(
  "prompts only for a dangerous Codex command on request",
  options("on_request"),
  async ({ client, agentType, backend }) => {
    const codexHome = backend.env.CODEX_HOME;
    assert.ok(codexHome);
    const configPath = join(codexHome, "config.toml");
    writeFileSync(
      configPath,
      'approvals_reviewer = "auto_review"\n' + readFileSync(configPath, "utf8")
    );

    const tid = await client.createTask(
      agentType,
      "run command rm -f absent-codex-approval-fixture",
      "blank"
    );
    const prompt = await pendingPrompt(client, tid);
    assert.equal(prompt.input.command, "rm -f absent-codex-approval-fixture");
    answer(client, prompt, "allow");
    assert.equal((await waitForResult(client, tid)).is_error, false);
    await client.waitForTurnIdle(tid);
    assertCleared(client, tid, prompt.tool_use_id);

    const cursor = client.frames.length;
    client.sendMessage(tid, runCommand);
    await client.waitForTurnIdle(tid, () =>
      commandResults(client, tid, command).includes(marker)
    );
    assert.deepEqual(prompts(client, cursor), []);
  }
);

// Codex withdraws a server approval request when its turn is interrupted.
harnessTest(
  "withdraws a Codex approval on interrupt",
  options("untrusted", "ask"),
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, runCommand, "blank");
    const prompt = await pendingPrompt(client, tid);
    client.interrupt(tid);
    const result = await waitForResult(client, tid);
    assert.equal(result.end_reason, "interrupted");
    await client.waitForTurnIdle(tid, (task) => !task.pendingPermission);

    const reply = "reply after interrupted approval";
    answer(client, prompt, "allow");
    client.sendMessage(tid, `reply with "${reply}"`);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) => block.type === "text" && block.text.trim() === reply
      )
    );
    assert.deepEqual(commandResults(client, tid, command), []);
    assertCleared(client, tid, prompt.tool_use_id);
    client.assertHealthy();
  }
);

// Codex applies CyDo's MCP tool approval override under untrusted.
harnessTest(
  "allows CyDo MCP tools under Codex untrusted",
  {
    ...options("untrusted", "ask"),
    backendLogPath: "/tmp/codex-approval-backend.log",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      'call task research reply with "codex approval child done"'
    );
    const child = await client.waitFor(
      "CyDo subtask created by Codex",
      () => client.childTids(tid, "subtask")[0]
    );
    await client.waitFor(
      "completed CyDo subtask",
      () => client.tasks.get(child)?.status === "completed"
    );
    assert.equal((await waitForResult(client, tid)).is_error, false);
    await client.waitForTurnIdle(tid);
    assert.deepEqual(prompts(client), []);
    assert.doesNotMatch(
      readFileSync("/tmp/codex-approval-backend.log", "utf8"),
      /unknown method/i
    );
  }
);
