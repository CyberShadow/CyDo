import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";
import type { HarnessClient } from "../../web/src/headless/client";
import type { AgentType } from "../lib/agent";
import { harnessTest } from "../lib/harness";
import { readGeminiRequests } from "../lib/gemini-capture";
import { rawSource } from "../lib/raw-source";

const workspace = "/tmp/cydo-test-workspace";
const backendLog = "/tmp/worktree-lock-backend.log";
const batchResult = "Continue your work using these results";

const askPolicy = `default_agent: opencode
log_level: trace
workspaces:
  local:
    root: ${workspace}
    permissions: {policy: ask, prompt_timeout: 3600}
`;

function logLine(pattern: RegExp, from = 0) {
  return readFileSync(backendLog, "utf8")
    .split("\n")
    .findIndex((line, index) => index >= from && pattern.test(line));
}

function logMillis(index: number) {
  const line = readFileSync(backendLog, "utf8").split("\n")[index]!;
  return Date.parse(line.split(" ", 1)[0]! + "Z");
}

function markerTimes(path: string) {
  return existsSync(path)
    ? readFileSync(path, "utf8").trim().split(/\s+/).filter(Boolean).map(BigInt)
    : [];
}

function lockLog() {
  return readFileSync(backendLog, "utf8")
    .split("\n")
    .filter((line) => /worktree-lock|carrier |tool-gate/.test(line))
    .join("\n");
}

function waitForLog(client: HarnessClient, pattern: RegExp, from = 0) {
  return client.waitFor(
    () => `backend log line ${pattern}; the lock logged:\n${lockLog()}`,
    () => {
      const index = logLine(pattern, from);
      return index >= 0 && { index };
    },
  );
}

/** Position of the first matching event of a task in the client's frames. */
function eventIndex(
  client: HarnessClient,
  tid: number,
  match: (event: { type: string; item_id?: string }, wire: string) => boolean,
  cursor = 0,
) {
  return client.frames.findIndex(
    (frame, index) =>
      index >= cursor &&
      "event" in frame &&
      frame.tid === tid &&
      match(frame.event, JSON.stringify(frame.event)),
  );
}

function waitForEvent(
  client: HarnessClient,
  tid: number,
  label: string,
  match: Parameters<typeof eventIndex>[2],
  cursor = 0,
) {
  return client.waitFor(`${label} in task ${tid}`, () => {
    const index = eventIndex(client, tid, match, cursor);
    return index >= 0 && { index };
  });
}

/**
 * Position of the catalog update showing that a task started working. These
 * reach every client, in order with the other tasks' events.
 */
function waitForActivity(client: HarnessClient, tid: number, cursor: number) {
  return client.waitFor(`task ${tid} starts working`, () => {
    const index = client.frames.findIndex(
      (frame, index) =>
        index >= cursor &&
        "task" in frame &&
        frame.task.tid === tid &&
        frame.task.isProcessing === true,
    );
    return index >= 0 && { index };
  });
}

function itemIdOf(client: HarnessClient, tid: number, block: object) {
  const task = client.tasks.get(tid)!;
  const [key] = [...task.blocks].find(([, value]) => value === block)!;
  return [...task.itemIdMap].find(([, value]) => value === key)?.[0];
}

/** Wait for the result of the one native (non-CyDo) call mentioning `text`. */
async function nativeResult(
  client: HarnessClient,
  tid: number,
  text: string,
  cursor = 0,
) {
  const itemId = await client.waitFor(
    `native call mentioning ${text} in task ${tid}`,
    () => {
      const call = [...client.tasks.get(tid)!.blocks.values()].find(
        (block) =>
          block.type === "tool_use" &&
          block.toolServer !== "cydo" &&
          JSON.stringify(block.input ?? null).includes(text),
      );
      return call && itemIdOf(client, tid, call);
    },
  );
  return waitForEvent(
    client,
    tid,
    `result of the native call mentioning ${text}`,
    (event) => event.type === "item/result" && event.item_id === itemId,
    cursor,
  );
}

async function onlyChild(client: HarnessClient, parent: number) {
  return client.waitForOne(`child of task ${parent}`, () =>
    client.childTids(parent, "subtask"),
  );
}

/** A completed writer that shares the worktree of its idle parent. */
async function finishedSharedWriter(
  client: HarnessClient,
  agentType: AgentType,
) {
  const parent = await client.createTask(
    agentType,
    'call task test_shared_writer reply with "first-writer-done"',
    "isolated",
  );
  const child = await onlyChild(client, parent);
  await client.waitForTurnIdle(child, (task) => task.status === "completed");
  await client.waitForTurnIdle(parent, (task) => {
    if (agentType !== "agy") return task.status === "alive";
    // agy's Task returned at once, so the result wakes the idle parent.
    const [wake] = client.systemMessages(task, batchResult);
    return (
      wake !== undefined &&
      task.messages
        .slice(task.messages.indexOf(wake) + 1)
        .some((message) => message.type === "assistant")
    );
  });
  return { parent, child };
}

// Every harness: a writer child that shares its caller's worktree does nothing
// until the caller's Task call is waiting. agy has its own test below.
harnessTest(
  "starts a writer child only once its parent's Task call waits",
  {
    except: ["agy"],
    because: "agy declares toolCallWaitUnbounded = false, so no call waits",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    // A queued child is launched, and so can act, only after its grant.
    const release = "first-activity.release";
    const parent = await client.createTask(
      agentType,
      `call task test_shared_writer hold reply ${release}`,
      "isolated",
    );
    const child = await onlyChild(client, parent);
    const granted = await waitForLog(
      client,
      new RegExp(`worktree-lock grant k=${parent} tid=${child} origin=child`),
    );
    const queued = logLine(
      new RegExp(`worktree-lock queue k=${parent} tid=${child} origin=child`),
    );
    const waiting = logLine(
      new RegExp(`carrier waiting tid=${parent} tool=Task `),
    );
    assert.ok(queued >= 0, "the child was not queued behind its parent");
    assert.ok(
      waiting > queued && granted.index > waiting,
      `expected queue (${queued}) < waiting (${waiting}) < grant (${granted.index})`,
    );
    const activity = await client.waitFor(
      "first child model request",
      () => markerTimes(join(backend.wsDir, `${release}.interval`))[0],
    );
    assert.ok(activity >= BigInt(logMillis(granted.index)));
    writeFileSync(join(backend.wsDir, release), "");
    await client.waitForTurnIdle(parent, (task) => task.status === "alive");
  },
);

for (const first of ["ask", "shell"] as const) {
  // Every harness: one model response holding an Ask to a task that shares the
  // worktree and a native write, in both orders. Copilot uses create.
  harnessTest(
    `keeps a native write and an Ask to a sharing writer apart, ${first === "shell" ? "write" : first} first`,
    { backendLogPath: backendLog },
    async ({ client, agentType, backend }) => {
      const release = `mixed-${first}.release`;
      const marker = `mixed-${first}.marker`;
      const markerPath = join(backend.wsDir, marker);
      const { parent, child } = await finishedSharedWriter(client, agentType);

      const cursor = client.frames.length;
      client.sendMessage(
        parent,
        `mixed calls ${first}-first ${child} ${release} ${marker}`,
      );
      const question = await waitForActivity(client, child, cursor);
      const targetGrant = await waitForLog(
        client,
        new RegExp(`worktree-lock grant k=${parent} tid=${child} origin=pump`),
      );
      const interval = join(backend.wsDir, `${release}.interval`);
      await client.waitFor(
        "target is executing its held model request",
        () => markerTimes(interval).length === 1,
      );
      const wroteBeforeRelease = existsSync(markerPath);
      writeFileSync(join(backend.wsDir, release), "");

      const write = await nativeResult(client, parent, marker, cursor);
      const targetEnd = await waitForEvent(
        client,
        child,
        "target turn result",
        (event) => event.type === "turn/result",
        question.index,
      );
      const targetRelease = await waitForLog(
        client,
        new RegExp(`worktree-lock release k=${parent} tid=${child} `),
        targetGrant.index + 1,
      );
      const asked = await client.waitFor(
        "Ask returns",
        () => client.toolBlocks(parent, "cydo:Ask")[0]?.result,
      );
      assert.equal(asked.isError ?? false, false);
      assert.equal(existsSync(markerPath), true);
      assert.ok(
        write.index < question.index || write.index > targetEnd.index,
        "the native write finished during the Ask target's turn",
      );
      const [targetStart, targetEndMarker] = markerTimes(interval).map(
        (ms) => ms * 1_000_000n,
      );
      // Copilot's native create makes one file. Its creation and modification
      // timestamps record that write without relying on the result row.
      const [writeStart, writeEnd] =
        agentType === "copilot"
          ? (() => {
              const { birthtimeNs, mtimeNs } = statSync(markerPath, {
                bigint: true,
              });
              return [birthtimeNs, mtimeNs];
            })()
          : markerTimes(markerPath);
      assert.ok(
        targetStart && targetEndMarker && writeStart && writeEnd,
        `missing interval marker: target ${targetStart}–${targetEndMarker}, write ${writeStart}–${writeEnd}`,
      );
      assert.ok(
        writeEnd < targetStart ||
          (writeStart >= targetEndMarker &&
            writeStart >= BigInt(logMillis(targetRelease.index)) * 1_000_000n),
        "the native write overlapped the target's held request",
      );
      const sequential = ["claude", "codex", "pi"].includes(agentType);
      // Sequential harnesses run the shell only after Ask returns. agy's Ask
      // returns at once, and its target starts after the turn ends.
      if (first === "ask" && sequential)
        assert.equal(wroteBeforeRelease, false);
      if (first === "shell" && sequential)
        assert.equal(wroteBeforeRelease, true);
      if (agentType === "agy") assert.equal(wroteBeforeRelease, true);
      await client.waitForTurnIdle(
        child,
        (task) => task.status === "completed",
      );
      await client.waitForTurnIdle(parent);
    },
  );
}

/**
 * Ask a sharing writer and write from the shell in one response. The policy
 * prompt delays the shell's permission until the writer holds the worktree.
 */
async function expectHeldShell(
  client: HarnessClient,
  agentType: AgentType,
  wsDir: string,
  beforeAsking: (command: string, marker: string) => Promise<void> = () =>
    Promise.resolve(),
) {
  const release = "held-shell.release";
  const marker = "held-shell.marker";
  const markerPath = join(wsDir, marker);
  // The command the "mixed calls" fixture issues.
  await beforeAsking(`touch '${markerPath}'`, markerPath);
  const { parent, child } = await finishedSharedWriter(client, agentType);

  const cursor = client.frames.length;
  client.sendMessage(
    parent,
    `mixed calls ask-first ${child} ${release} ${marker}`,
  );
  await waitForActivity(client, child, cursor);
  const prompt = await client.waitFor(
    "shell permission prompt",
    () => client.tasks.get(parent)?.pendingPermission ?? undefined,
  );
  const childGrant = await waitForLog(
    client,
    new RegExp(`worktree-lock grant k=${parent} tid=${child} origin=pump`),
  );
  assert.ok(childGrant.index > 0);
  assert.equal(existsSync(markerPath), false);
  client.answerPermission(parent, JSON.stringify({ behavior: "allow" }));
  const item = `item=${prompt.toolUseId} `;
  await waitForLog(client, new RegExp(`tool-gate tid=${parent} .*${item}held`));
  assert.equal(existsSync(markerPath), false);
  assert.equal(
    logLine(new RegExp(`tool-gate tid=${parent} .*${item}admitted`)),
    -1,
  );

  writeFileSync(join(wsDir, release), "");
  await nativeResult(client, parent, marker, cursor);
  assert.equal(existsSync(markerPath), true);
  assert.ok(logLine(new RegExp(`${item}admitted`)) >= 0);
  await client.waitForTurnIdle(parent, (task) => !task.pendingPermission);
}

/** Make the real OpenCode server store an "always" approval for `command`. */
async function saveShellApproval(command: string, marker: string) {
  const password = "saved-approval-fixture";
  const server = spawn("opencode", ["serve", "--stdio", "--port", "0"], {
    cwd: workspace,
    env: {
      ...process.env,
      OPENCODE_PASSWORD: password,
      OPENCODE_CONFIG_CONTENT: JSON.stringify({
        permissions: [{ action: "*", resource: "*", effect: "ask" }],
      }),
    },
    stdio: ["pipe", "pipe", "inherit"],
  });
  const exited = once(server, "exit");
  const events = new AbortController();
  try {
    const [readiness] = (await once(
      createInterface({ input: server.stdout }),
      "line",
    )) as [string];
    const { url } = JSON.parse(readiness) as { url: string };
    const authorization = `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}`;
    const api = async (path: string, body: unknown) => {
      const response = await fetch(url + path, {
        method: "POST",
        headers: { authorization, "content-type": "application/json" },
        body: JSON.stringify(body),
      });
      assert.ok(response.ok, `${path}: ${response.status}`);
      const text = await response.text();
      return text ? (JSON.parse(text) as { data: { id: string } }) : undefined;
    };
    const session = (await api("/api/session", {
      title: "saved approval",
      location: { directory: workspace },
    }))!.data.id;
    const stream = await fetch(
      `${url}/api/event?types=permission.asked&types=session.execution.succeeded`,
      { headers: { authorization }, signal: events.signal },
    );
    const lines = createInterface({ input: Readable.from(stream.body!) })[
      Symbol.asyncIterator
    ]();
    const next = async () => {
      for (;;) {
        const { value, done } = await lines.next();
        assert.ok(!done, "OpenCode event stream closed");
        if (value.startsWith("data:"))
          return JSON.parse(value.slice(5)) as {
            type: string;
            data: { id: string };
          };
      }
    };
    const run = async (id: string) => {
      await api(`/api/session/${session}/prompt`, {
        id,
        text: `run command ${command}`,
        delivery: "steer",
      });
      let asked = 0;
      for (;;) {
        const event = await next();
        if (event.type === "session.execution.succeeded") return asked;
        if (event.type !== "permission.asked") continue;
        asked++;
        await api(`/api/session/${session}/permission/${event.data.id}/reply`, {
          decision: "always",
        });
      }
    };
    assert.ok((await run("msg_fixture_save")) > 0);
    rmSync(marker);
    // The approval is in the profile: the same command no longer asks.
    assert.equal(await run("msg_fixture_replay"), 0);
    rmSync(marker);
  } finally {
    events.abort();
    server.kill("SIGTERM");
    await exited;
  }
}

// OpenCode gates at its permission reply, and saved approvals must not
// settle the ask before CyDo sees it.
harnessTest(
  "holds a shell permission that a saved approval in the profile would settle",
  {
    only: ["opencode"],
    because: "only OpenCode stores native approvals in its profile",
    cydoConfig: askPolicy,
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    await expectHeldShell(client, agentType, backend.wsDir, saveShellApproval);
  },
);

/** Background the `index`th Task call of a task, so its turn can go on. */
async function backgroundTaskCall(
  client: HarnessClient,
  tid: number,
  index: number,
) {
  const call = await client.waitFor(`Task call ${index} of task ${tid}`, () => {
    const block = client.toolBlocks(tid, "cydo:Task")[index];
    return block && itemIdOf(client, tid, block);
  });
  client.backgroundToolCall(tid, call);
}

/**
 * Put a writer child in charge of its parent's worktree and leave the parent
 * free to take a user message: background the parent's waiting Task call.
 */
async function heldWriterBesideIdleParent(
  client: HarnessClient,
  agentType: AgentType,
  release: string,
) {
  const parent = await client.createTask(
    agentType,
    `call task test_shared_writer hold reply ${release}`,
    "isolated",
  );
  const child = await onlyChild(client, parent);
  await waitForLog(
    client,
    new RegExp(`worktree-lock grant k=${parent} tid=${child} origin=child`),
  );
  await backgroundTaskCall(client, parent, 0);
  await client.waitForTurnIdle(parent);
  assert.ok(client.tasks.get(child)?.isProcessing);
  return parent;
}

/** Wait until the gate holds `count` native calls of a task. */
async function waitForHeld(client: HarnessClient, tid: number, count: number) {
  const held = new RegExp(`tool-gate tid=[0-9]* owner=${tid} item=(\\S+) held`);
  const items = await client.waitFor(
    `${count} held calls of task ${tid}`,
    () => {
      const items = readFileSync(backendLog, "utf8")
        .split("\n")
        .flatMap((line) => held.exec(line)?.[1] ?? []);
      return new Set(items).size === count && [...new Set(items)];
    },
  );
  for (const item of items)
    assert.equal(logLine(new RegExp(`item=${item} admitted`)), -1);
  return items;
}

// Copilot gates native tools at its permission reply.
harnessTest(
  "holds Copilot's view, create and edit while a sharing writer holds the worktree",
  {
    only: ["copilot"],
    because: "view, create and edit are Copilot's built-in file tools",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const directory = join(backend.wsDir, "gate-files");
    mkdirSync(directory);
    writeFileSync(join(directory, "view.txt"), "view-fixture-content\n");
    writeFileSync(join(directory, "edit.txt"), "before\n");
    const release = "gate-files.release";
    const parent = await heldWriterBesideIdleParent(client, agentType, release);

    client.sendMessage(parent, `use builtin file tools ${directory}`);
    const items = await waitForHeld(client, parent, 3);
    assert.equal(existsSync(join(directory, "create.txt")), false);
    assert.equal(readFileSync(join(directory, "edit.txt"), "utf8"), "before\n");
    for (const item of items)
      assert.equal(
        eventIndex(
          client,
          parent,
          (event) => event.type === "item/result" && event.item_id === item,
        ),
        -1,
      );

    writeFileSync(join(backend.wsDir, release), "");
    for (const item of items)
      await waitForEvent(
        client,
        parent,
        `result of held tool ${item}`,
        (event) => event.type === "item/result" && event.item_id === item,
      );
    assert.equal(
      readFileSync(join(directory, "create.txt"), "utf8"),
      "created\n",
    );
    assert.equal(readFileSync(join(directory, "edit.txt"), "utf8"), "after\n");
    await client.waitForTurnIdle(parent);
  },
);

harnessTest(
  "holds a Copilot subagent's tool under its owner's admission",
  {
    only: ["copilot"],
    because: "Copilot's native subagent tools ask through the owner session",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const path = join(backend.wsDir, "nested-create.txt");
    const release = "nested-gate.release";
    const { parent, child } = await finishedSharedWriter(client, agentType);
    // The parent holds the worktree while a user drives its finished child.
    client.sendMessage(parent, `hold reply ${release}`);
    await client.waitFor(
      "parent turn open",
      () => client.tasks.get(parent)?.isProcessing,
    );
    client.resumeTask(child);
    await client.waitFor("child resumed", () => client.tasks.get(child)?.alive);

    client.sendMessage(
      child,
      `copilot subagent sync general-purpose: use builtin create ${path}`,
    );
    const [item] = await waitForHeld(client, child, 1);
    assert.equal(existsSync(path), false);
    const subagent = await client.waitForOne("native subagent task", () =>
      [...client.tasks.values()].filter(
        (task) =>
          task.parentTid === child && task.resourceKind === "copilot_subagent",
      ),
    );
    client.subscribeHistory(subagent.tid!);
    // The call belongs to the subagent, not to the owner's own transcript.
    await waitForEvent(
      client,
      subagent.tid!,
      "nested create call",
      (event) => event.type === "item/started" && event.item_id === item,
    );
    const attributed = `tool-gate tid=${subagent.tid} owner=${child} item=${item}`;
    await waitForLog(client, new RegExp(`${attributed} held`));

    writeFileSync(join(backend.wsDir, release), "");
    await waitForEvent(
      client,
      subagent.tid!,
      "nested create result",
      (event) => event.type === "item/result" && event.item_id === item,
    );
    assert.equal(readFileSync(path, "utf8"), "created\n");
    await waitForLog(client, new RegExp(`${attributed} admitted`));
    await waitForLog(client, new RegExp(`${attributed} settled`));
    await client.waitForTurnIdle(child);
  },
);

// agy cannot wait for a CyDo call, so Task returns at once and the writer
// child starts when the caller's turn ends.
harnessTest(
  "returns agy's Task at once and runs its writer child after the turn",
  {
    only: ["agy"],
    because: "only agy declares toolCallWaitUnbounded = false",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const release = "agy-turn.release";
    const requestCursor = readGeminiRequests().length;
    const parent = await client.createTask(
      agentType,
      `hold-after-result ${release} call task test_shared_writer reply with "agy-writer-done"`,
      "isolated",
    );
    const child = await onlyChild(client, parent);
    const returned = await client.waitFor(
      "Task returns during the turn",
      () => client.toolBlocks(parent, "cydo:Task")[0]?.result,
    );
    const note = JSON.stringify(returned.content);
    assert.match(note, /End your turn now/);
    assert.match(note, /only after you end your turn/);
    assert.ok(client.tasks.get(parent)?.isProcessing);
    await waitForLog(
      client,
      new RegExp(`worktree-lock queue k=${parent} tid=${child} origin=child`),
    );
    assert.equal(client.tasks.get(child)?.status, "pending");
    assert.equal(
      logLine(new RegExp(`worktree-lock grant k=${parent} tid=${child} `)),
      -1,
    );
    assert.equal(logLine(new RegExp(`carrier waiting tid=${parent} `)), -1);

    writeFileSync(join(backend.wsDir, release), "");
    await client.waitForTurnIdle(child, (task) => task.status === "completed");
    await client.waitForTurnIdle(parent, (task) => {
      const wakes = client.systemMessages(task, batchResult);
      assert.ok(wakes.length <= 1, "the parent was woken more than once");
      return (
        wakes.length === 1 &&
        task.messages
          .slice(task.messages.indexOf(wakes[0]!) + 1)
          .some((message) => message.type === "assistant")
      );
    });
    const ended = logLine(
      new RegExp(
        `worktree-lock release k=${parent} tid=${parent} .*reason=idle`,
      ),
    );
    const granted = logLine(
      new RegExp(`worktree-lock grant k=${parent} tid=${child} origin=child`),
    );
    assert.ok(
      ended >= 0 && granted > ended,
      `expected the parent's turn to end (${ended}) before the grant (${granted})`,
    );
    assert.match(
      client
        .systemMessages(parent, batchResult)
        .map((m) => JSON.stringify(m))[0]!,
      /agy-writer-done/,
    );

    // View source leads back to what agy was told, both times.
    const source = (seq: number) => rawSource(backend, parent, seq);
    const [taskCall] = client.toolBlocks(parent, "cydo:Task");
    const item = itemIdOf(client, parent, taskCall!);
    const { index } = await waitForEvent(
      client,
      parent,
      "Task result",
      (event) => event.type === "item/result" && event.item_id === item,
    );
    const result = (await source(
      (client.frames[index] as { seq: number }).seq,
    )) as {
      method: string;
      params: { update: { sessionUpdate: string; rawOutput: string } };
    };
    assert.equal(result.method, "session/update");
    assert.equal(result.params.update.sessionUpdate, "tool_call_update");
    assert.match(
      (
        JSON.parse(result.params.update.rawOutput) as {
          result: { note: string };
        }
      ).result.note,
      /^This call did not wait\. End your turn now/,
    );

    const [wake] = client.systemMessages(parent, batchResult);
    const prompts = (await Promise.all([wake!.seq!].flat().map(source))) as {
      method?: string;
      params?: { prompt: { type: string; text?: string }[] };
    }[];
    const prompt = prompts.find((raw) => raw.method === "session/prompt");
    assert.match(
      prompt?.params?.prompt.map((block) => block.text).join("\n") ?? "",
      /Sub-task results[\s\S]*agy-writer-done/,
    );
    assert.equal(client.systemMessages(parent, batchResult).length, 1);
    assert.equal(
      readGeminiRequests()
        .slice(requestCursor)
        .filter(
          ({ userText, isToolOutput }) =>
            !isToolOutput &&
            userText?.startsWith("[SYSTEM: Sub-task results]") &&
            userText.includes("agy-writer-done"),
        ).length,
      1,
    );
  },
);

// Killing a writer that is still queued must answer whoever waits for it, and
// must leave nothing to run later.
harnessTest(
  "returns the Task call of a queued writer child that is killed",
  {
    except: ["agy", "opencode"],
    because:
      "queuing behind a sharing writer while a caller waits needs a backgrounded Task call; agy declares toolCallWaitUnbounded = false and OpenCode cannot background a call",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const release = "kill-queued.release";
    const parent = await heldWriterBesideIdleParent(client, agentType, release);
    const [holder] = client.childTids(parent, "subtask");

    client.sendMessage(
      parent,
      'call task test_shared_writer reply with "queued-writer-done"',
    );
    const queued = await client.waitFor("second child", () =>
      client.childTids(parent, "subtask").find((tid) => tid !== holder),
    );
    await waitForLog(
      client,
      new RegExp(`worktree-lock queue k=${parent} tid=${queued} `),
    );
    client.killTask(queued, "task");
    await waitForLog(
      client,
      new RegExp(`worktree-lock drop k=${parent} tid=${queued} .*reason=kill`),
    );
    assert.equal(client.tasks.get(holder!)?.status, "active");
    // The caller resumes once the writer that holds the worktree is done.
    writeFileSync(join(backend.wsDir, release), "");
    const returned = await client.waitFor(
      "second Task call returns",
      () => client.toolBlocks(parent, "cydo:Task")[1]?.result,
    );
    assert.match(
      JSON.stringify(returned.content),
      /Killed by the user|cancelled before it started/,
    );
    await client.waitForTurnIdle(
      holder!,
      (task) => task.status === "completed",
    );
    await client.waitForTurnIdle(parent);
    assert.equal(client.tasks.get(queued)?.status, "failed");
    assert.equal(client.tasks.get(queued)?.isProcessing, false);
    assert.equal(
      logLine(new RegExp(`worktree-lock grant k=${parent} tid=${queued} `)),
      -1,
    );
  },
);

for (const action of ["killed", "archived"] as const) {
  // The queued recipient is a finished writer. Settle its question for the asker.
  harnessTest(
    `returns an Ask when the finished writer holding its question is ${action}`,
    {
      except: ["agy", "opencode"],
      because:
        "queuing behind a sharing writer while a caller waits needs a backgrounded Task call; agy declares toolCallWaitUnbounded = false and OpenCode cannot background a call",
      backendLogPath: backendLog,
    },
    async ({ client, agentType, backend }) => {
      const release = "kill-mail.release";
      const { parent, child } = await finishedSharedWriter(client, agentType);
      client.sendMessage(
        parent,
        `call task test_shared_writer hold reply ${release}`,
      );
      const holder = await client.waitFor("second child", () =>
        client.childTids(parent, "subtask").find((tid) => tid !== child),
      );
      await waitForLog(
        client,
        new RegExp(
          `worktree-lock grant k=${parent} tid=${holder} origin=child`,
        ),
      );
      await backgroundTaskCall(client, parent, 1);
      await client.waitForTurnIdle(parent);

      client.sendMessage(parent, `call ask ${child} are you there`);
      const queuedMail = new RegExp(
        `worktree-lock queue k=${parent} tid=${child} origin=pump`,
      );
      await waitForLog(client, queuedMail);
      if (action === "killed") client.killTask(child, "task");
      else await client.archiveTask(child);
      await waitForLog(
        client,
        new RegExp(
          `worktree-lock drop k=${parent} tid=${child} .*reason=${action === "killed" ? "kill" : "archive"}`,
        ),
      );
      // The caller resumes once the writer that holds the worktree is done.
      writeFileSync(join(backend.wsDir, release), "");
      const asked = await client.waitFor(
        "Ask returns",
        () => client.toolBlocks(parent, "cydo:Ask")[0]?.result,
      );
      await client.waitForTurnIdle(
        holder,
        (task) => task.status === "completed",
      );
      await client.waitForTurnIdle(parent);
      // The call may first hand over the other writer's batch. The question
      // itself must still end, as an error of that call or of a later delivery.
      const task = client.tasks.get(parent)!;
      await client.waitFor(
        () =>
          `failure of the question; Ask returned ${JSON.stringify(asked.content)}; ` +
          `killed task ${client.tasks.get(child)?.status}; messages ` +
          `${JSON.stringify(task.messages.slice(-6))}; the lock logged:\n${lockLog()}`,
        () => {
          const delivered = JSON.stringify([
            client.toolBlocks(parent, "cydo:Ask")[0]?.result,
            client.tasks.get(parent)!.messages,
          ]);
          return (
            action === "killed"
              ? /Killed by the user|cancelled before|was killed/i
              : /Task was archived/
          ).test(delivered);
        },
      );
      // The finished task keeps its result.
      assert.equal(client.tasks.get(child)?.status, "completed");
      assert.equal(client.tasks.get(child)?.isProcessing, false);
      assert.equal(
        readFileSync(backendLog, "utf8")
          .split("\n")
          .slice(logLine(queuedMail))
          .some((line) =>
            line.includes(`worktree-lock grant k=${parent} tid=${child} `),
          ),
        false,
      );
    },
  );
}

// agy can leave a newly created writer pending while its parent continues.
for (const noResume of [false, true]) {
  // agy returns from Task before the new sharing writer can start.
  harnessTest(
    `restores a queued agy child as a failed batch slot after restart${noResume ? " with no resume" : ""}`,
    {
      only: ["agy"],
      because:
        "only agy can return its Task result without letting a sharing child run",
      backendLogPath: backendLog,
    },
    async ({ client, agentType, backend }) => {
      const parent = await client.createTask(
        agentType,
        'hold-after-result restart-turn.release call task test_shared_writer reply with "must-not-start"',
        "isolated",
      );
      const child = await onlyChild(client, parent);
      await client.waitFor(
        "Task returns while the child is still queued",
        () =>
          client.tasks.get(child)?.status === "pending" &&
          client.toolBlocks(parent, "cydo:Task")[0]?.result,
      );
      async function restart() {
        client.disconnect();
        await backend.restart(noResume ? ["server", "--no-resume-tasks"] : []);
        await client.reconnect();
        await client.reloadHistory(parent);
      }
      await restart();
      if (noResume) {
        async function assertParked() {
          await client.waitFor(
            "the failed slot is parked on the paused parent",
            () =>
              client.tasks.get(child)?.status === "failed" &&
              client.tasks.get(parent)?.paused,
          );
          assert.equal(client.tasks.get(parent)?.isProcessing, false);
          assert.equal(client.tasks.get(child)?.isProcessing, false);
          assert.equal(
            client.systemMessages(client.tasks.get(parent)!, batchResult)
              .length,
            0,
          );
        }
        await assertParked();
        await restart();
        await assertParked();
        client.send({ type: "unpause", tid: parent });
      }
      await client.waitFor(
        "recovery delivers the failed slot",
        () =>
          client.tasks.get(child)?.status === "failed" &&
          client
            .systemMessages(client.tasks.get(parent)!, batchResult)
            .some((message) =>
              /never started.*may create it again/i.test(
                JSON.stringify(message),
              ),
            ),
      );
      assert.equal(client.tasks.get(child)?.isProcessing, false);
      await client.waitForTurnIdle(parent);
      assert.equal(
        client.systemMessages(client.tasks.get(parent)!, batchResult).length,
        1,
      );
    },
  );
}

const missingOutputs = "Missing declared outputs";

/**
 * An idle, user-owned writer with commit output whose worktree a sharing
 * writer then holds with uncommitted edits. The holder commits them before it
 * lets go.
 */
async function idleCommitWriterBesideDirtyHolder(
  client: HarnessClient,
  agentType: AgentType,
  wsDir: string,
) {
  const parent = await client.createTask(
    agentType,
    "call task test_commit_child_inherit run command echo own > own.txt && git add . && git commit -m own",
    "isolated",
  );
  const child = await onlyChild(client, parent);
  await client.waitForTurnIdle(child, (task) => task.status === "completed");
  await client.waitForTurnIdle(parent, (task) => task.status === "alive");
  // Let the finished child's process exit before waking it.
  await waitForEnded(client, child);
  client.subscribeHistory(child);
  await client.reloadHistory(child);
  const reopened = readFileSync(backendLog, "utf8").split("\n").length - 1;
  client.sendMessage(child, 'reply with "child-idle"');
  const adopted = await waitForLog(
    client,
    new RegExp(`worktree-lock adopt k=${parent} tid=${child} `),
    reopened,
  );
  await waitForLog(
    client,
    new RegExp(`worktree-lock release k=${parent} tid=${child} `),
    adopted.index + 1,
  );
  await client.waitForTurnIdle(child, (task) => task.status === "alive");

  const held = join(wsDir, "peer.held");
  const release = join(wsDir, "peer.release");
  const run =
    agentType === "codex" ? "run command with timeout 10000" : "run command";
  client.sendMessage(
    parent,
    `${run} echo peer > peer.txt && touch ${held} && while [ ! -f ${release} ]; do sleep 0.1; done && git add . && git commit -m peer`,
  );
  await client.waitFor("holder has uncommitted edits", () => existsSync(held));
  return {
    parent,
    child,
    release: () => {
      writeFileSync(release, "");
    },
  };
}

const endChecksLine = (event: string, parent: number, child: number) =>
  new RegExp(
    `worktree-lock ${event} k=${parent} tid=${child} origin=end-checks`,
  );

function waitForEnded(
  client: HarnessClient,
  tid: number,
  status?: "completed",
) {
  return client.waitFor(
    () => `task ${tid} to end; the lock logged:\n${lockLog()}`,
    () => {
      const task = client.tasks.get(tid)!;
      return (
        !task.alive && !task.isProcessing && (!status || task.status === status)
      );
    },
  );
}

/** The number of user-visible messages of a task that carry `text`. */
function userMessageCount(client: HarnessClient, tid: number, text: string) {
  return client.tasks
    .get(tid)!
    .messages.filter(
      (message) =>
        message.type === "user" && JSON.stringify(message).includes(text),
    ).length;
}

/** Assert on the reloaded history that the End checks asked for no fix-up. */
async function assertNoOutputFixup(client: HarnessClient, tid: number) {
  await client.reloadHistory(tid);
  assert.equal(userMessageCount(client, tid, "child-idle"), 1);
  assert.equal(client.systemMessages(tid, missingOutputs).length, 0);
}

const endQueueOptions = {
  backendLogPath: backendLog,
} satisfies Parameters<typeof harnessTest>[1];

harnessTest(
  "holds an idle commit writer's End checks until the sharing writer releases",
  endQueueOptions,
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    client.closeStdin(child);
    await waitForLog(client, endChecksLine("queue", parent, child));
    assert.ok(client.tasks.get(child)?.alive);
    assert.equal(client.tasks.get(child)?.isProcessing, false);
    assert.equal(logLine(endChecksLine("grant", parent, child)), -1);

    release();
    await waitForLog(client, endChecksLine("grant", parent, child));
    await waitForEnded(client, child, "completed");
    await client.waitForTurnIdle(parent);
    await assertNoOutputFixup(client, child);
  },
);

harnessTest(
  "refuses Pause on a task whose End checks are queued and keeps them",
  endQueueOptions,
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    client.closeStdin(child);
    await waitForLog(client, endChecksLine("queue", parent, child));
    const refused = client.expectServerError(child, "Task is ending");
    client.send({ type: "pause", tid: child });
    await refused;
    assert.equal(client.tasks.get(child)?.paused ?? false, false);
    assert.equal(logLine(endChecksLine("drop", parent, child)), -1);

    release();
    await waitForLog(client, endChecksLine("grant", parent, child));
    await waitForEnded(client, child, "completed");
    await client.waitForTurnIdle(parent);
  },
);

for (const when of ["while queued", "as the holder releases"] as const) {
  harnessTest(
    `delivers a message sent to an ending writer ${when} exactly once`,
    endQueueOptions,
    async ({ client, agentType, backend }) => {
      const { parent, child, release } =
        await idleCommitWriterBesideDirtyHolder(
          client,
          agentType,
          backend.wsDir,
        );
      client.closeStdin(child);
      await waitForLog(client, endChecksLine("queue", parent, child));
      const cursor = client.frames.length;
      if (when === "as the holder releases") release();
      client.sendMessage(child, 'reply with "sent-while-ending"');
      const result = await waitForEvent(
        client,
        child,
        "result of the sent message's turn",
        (event) => event.type === "turn/result",
        cursor,
      );
      if (when === "while queued") {
        const exit = eventIndex(
          client,
          child,
          (event) => event.type === "process/exit",
          cursor,
        );
        assert.ok(exit === -1 || exit > result.index);
        release();
      }
      await waitForEnded(client, child, "completed");
      await client.waitForTurnIdle(parent);
      await assertNoOutputFixup(client, child);
      assert.equal(userMessageCount(client, child, "sent-while-ending"), 1);
    },
  );
}

for (const action of ["End now", "Kill"] as const) {
  harnessTest(
    `skips queued End checks on ${action}`,
    endQueueOptions,
    async ({ client, agentType, backend }) => {
      const { parent, child, release } =
        await idleCommitWriterBesideDirtyHolder(
          client,
          agentType,
          backend.wsDir,
        );
      client.closeStdin(child);
      await waitForLog(client, endChecksLine("queue", parent, child));
      if (action === "Kill") client.killTask(child, "task");
      else client.closeStdin(child);
      await waitForLog(client, endChecksLine("drop", parent, child));
      // The holder has not released yet.
      await waitForEnded(client, child);
      assert.ok(client.tasks.get(parent)?.isProcessing);

      release();
      await client.waitForTurnIdle(parent);
      assert.equal(logLine(endChecksLine("grant", parent, child)), -1);
      await assertNoOutputFixup(client, child);
    },
  );
}

harnessTest(
  "answers an Ask that arrives while End checks are queued before the task ends",
  endQueueOptions,
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    client.closeStdin(child);
    await waitForLog(client, endChecksLine("queue", parent, child));
    writeFileSync(join(backend.wsDir, "ask-now"), "");
    const cursor = client.frames.length;
    const asker = await client.createTask(
      agentType,
      `call ask ${child} held-answer ask-now`,
      "blank",
    );
    // The question joins the queue position of the End checks.
    await waitForLog(
      client,
      agentType === "agy"
        ? new RegExp(
            `carrier tid=${asker} tool=Ask .*outcome=returned-unbounded`,
          )
        : new RegExp(`carrier waiting tid=${asker} tool=Ask `),
    );
    assert.equal(
      eventIndex(
        client,
        child,
        (event) => event.type === "turn/result",
        cursor,
      ),
      -1,
    );

    release();
    const asked = await client.waitFor(
      "Ask returns",
      () => client.toolBlocks(asker, "cydo:Ask")[0]?.result,
    );
    assert.equal(asked.isError ?? false, false);
    await client.waitFor("Ask answer delivered", () =>
      JSON.stringify([
        asked.content,
        client.tasks.get(asker)?.messages,
      ]).includes("held-answer-done"),
    );
    await waitForEnded(client, child, "completed");
    await client.waitForTurnIdle(asker);
    await client.waitForTurnIdle(parent);
    await assertNoOutputFixup(client, child);
  },
);

harnessTest(
  "discards an idle writer's queued End checks on restart",
  endQueueOptions,
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    client.closeStdin(child);
    await waitForLog(client, endChecksLine("queue", parent, child));

    client.disconnect();
    await backend.restart();
    release();
    await client.reconnect();
    await client.reloadHistory(child);
    assert.equal(client.tasks.get(child)?.status, "alive");
    await client.waitForTurnIdle(parent);
    const parentCursor = client.frames.length;
    client.sendMessage(
      parent,
      'run command if [ -f peer.txt ] && [ -n "$(git status --porcelain -- peer.txt)" ]; then git add peer.txt && git commit -m peer; fi',
    );
    await waitForEvent(
      client,
      parent,
      "peer can continue after restart",
      (event) => event.type === "turn/result",
      parentCursor,
    );
    await client.waitForTurnIdle(parent);
    assert.equal(logLine(endChecksLine("grant", parent, child)), -1);
    await assertNoOutputFixup(client, child);

    const cursor = client.frames.length;
    const freshRelease = "restart-fresh-turn.release";
    client.sendMessage(child, `hold reply ${freshRelease}`);
    await client.waitFor(
      "fresh turn open after restart",
      () => client.tasks.get(child)?.isProcessing,
    );
    client.closeStdin(child);
    await client.waitFor(
      "fresh End is recorded",
      () => client.tasks.get(child)?.endRequested,
    );
    writeFileSync(join(backend.wsDir, freshRelease), "");
    await waitForEvent(
      client,
      child,
      "fresh turn finishes after restart",
      (event) => event.type === "turn/result",
      cursor,
    );
    await waitForEnded(client, child, "completed");
  },
);

harnessTest(
  "settles an Ask queued behind End checks exactly once after restart",
  {
    // One harness whose Ask call waits covers the recovery of the question.
    only: ["claude"],
    because: "Claude's Ask call waits for the answer",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    client.closeStdin(child);
    await waitForLog(client, endChecksLine("queue", parent, child));
    const asker = await askFromOutside(client, agentType, backend.wsDir, child);
    await waitForLog(
      client,
      new RegExp(`carrier waiting tid=${asker} tool=Ask `),
    );
    assert.equal(client.systemMessages(child, "held-answer").length, 0);

    client.disconnect();
    await backend.restart();
    release();
    await client.reconnect();
    await client.reloadHistory(child);
    await client.reloadHistory(asker);
    await client.waitFor(
      () => `the answer to reach the asker; the lock logged:\n${lockLog()}`,
      () => client.systemMessages(asker, "held-answer-done").length > 0,
    );
    await client.waitForTurnIdle(asker);
    await client.waitForTurnIdle(child);
    await client.waitForTurnIdle(parent);

    await client.reloadHistory(child);
    await client.reloadHistory(asker);
    assert.equal(
      client.systemMessages(child, "held-answer ask-now.release").length,
      1,
    );
    assert.equal(client.toolBlocks(child, "cydo:Answer").length, 1);
    assert.equal(client.systemMessages(asker, "held-answer-done").length, 1);
    // The restart discards the End request and its checks.
    assert.equal(logLine(endChecksLine("grant", parent, child)), -1);
    await assertNoOutputFixup(client, child);
  },
);

// No harness can queue End checks on a task whose own question is open: it is
// waiting, so End stays pending. agy's Ask returns at once, so one task can owe
// an answer in an open turn while it still waits for one.
harnessTest(
  "settles both open questions of an ending task exactly once after restart",
  {
    only: ["agy"],
    because: "only agy's Ask returns at once and leaves the question open",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const { parent, child, release } = await idleCommitWriterBesideDirtyHolder(
      client,
      agentType,
      backend.wsDir,
    );
    release();
    await client.waitForTurnIdle(parent);
    const answerer = await client.createTask(
      agentType,
      'reply with "answerer-ready"',
      "blank",
    );
    await client.waitForTurnIdle(answerer);
    client.sendMessage(
      child,
      `call ask ${answerer} held-answer outbound.release`,
    );
    await client.waitFor(
      "the outbound question to be in the answerer's turn",
      () =>
        client.tasks.get(answerer)?.isProcessing &&
        client.tasks.get(child)?.status === "waiting" &&
        !client.tasks.get(child)?.isProcessing,
    );
    const asker = await client.createTask(
      agentType,
      `call ask ${child} held-answer inbound.release`,
      "blank",
    );
    await client.waitFor(
      "the inbound question to open a turn",
      () => client.tasks.get(child)?.isProcessing,
    );
    client.closeStdin(child);
    await client.waitFor(
      "End is requested",
      () => client.tasks.get(child)?.endRequested,
    );
    assert.equal(logLine(endChecksLine("queue", parent, child)), -1);

    client.disconnect();
    await backend.restart();
    writeFileSync(join(backend.wsDir, "outbound.release"), "");
    writeFileSync(join(backend.wsDir, "inbound.release"), "");
    await client.reconnect();
    for (const tid of [child, asker]) {
      await client.reloadHistory(tid);
      await client.waitFor(
        () => `the answer to reach task ${tid}; the lock logged:\n${lockLog()}`,
        () => client.systemMessages(tid, "held-answer-done").length > 0,
      );
    }
    for (const tid of [answerer, child, asker, parent])
      await client.waitForTurnIdle(tid);
    for (const tid of [child, asker]) {
      await client.reloadHistory(tid);
      assert.equal(client.systemMessages(tid, "held-answer-done").length, 1);
    }
    assert.equal(client.tasks.get(child)?.endRequested ?? false, false);
  },
);

/**
 * Set whether a type is read-only in the project's task types, and return once
 * the backend has reloaded them and swept the worktree locks.
 */
async function reloadReadOnly(
  client: HarnessClient,
  type: "test_shared_writer" | "test_reload_writer",
  readOnly: boolean,
) {
  // Subscribes this client to reloads of the project's types.
  await client.requestTaskTypes("local", workspace);
  const cursor = client.frames.length;
  // The icon is visible to the browser, so it shows which file was loaded.
  const icon = readOnly ? "research" : "spike";
  const settings = `    icon: ${icon}\n    read_only: ${readOnly}\n`;
  const projectConfig = join(workspace, ".cydo");
  mkdirSync(projectConfig, { recursive: true });
  writeFileSync(
    join(projectConfig, "task-types.yaml"),
    `task_types:
  isolated:
    creatable_tasks:
      test_reload_writer:
        worktree: inherit
        prompt_template: prompts/blank.md
  test_reload_writer:
    model_class: small
    output_type: []
${type === "test_reload_writer" ? settings : `  ${type}:\n${settings}`}`,
  );
  await client.waitFor(`reloaded ${type} with icon ${icon}`, () =>
    client.frames
      .slice(cursor)
      .some(
        (frame) =>
          "type" in frame &&
          frame.type === "project_task_types_list" &&
          frame.type_info.some(
            (info) => info.name === type && info.icon === icon,
          ),
      ),
  );
  // A further round trip lets the sweep that follows the reload run.
  await client.requestTaskTypes("local", workspace);
}
/** A new root asks `tid`; CyDo delivers the question under `tid`'s grant. */
function askFromOutside(
  client: HarnessClient,
  agentType: AgentType,
  wsDir: string,
  tid: number,
) {
  writeFileSync(join(wsDir, "ask-now.release"), "");
  return client.createTask(
    agentType,
    `call ask ${tid} held-answer ask-now.release`,
    "blank",
  );
}

async function waitForAnswer(client: HarnessClient, asker: number) {
  const asked = await client.waitFor(
    "Ask returns",
    () => client.toolBlocks(asker, "cydo:Ask")[0]?.result,
  );
  assert.equal(asked.isError ?? false, false);
  await client.waitFor("Ask answer delivered", () =>
    JSON.stringify([asked.content, client.tasks.get(asker)?.messages]).includes(
      "held-answer-done",
    ),
  );
}

/**
 * A finished `test_shared_writer` child, and a `test_reload_writer` child of
 * the same parent that is held in its first turn.
 */
async function heldReloadWriter(
  client: HarnessClient,
  agentType: AgentType,
  wsDir: string,
) {
  // The mock records when a turn is held only for this release name.
  const release = "first-activity.release";
  const { parent, child: peer } = await finishedSharedWriter(client, agentType);
  await waitForEnded(client, peer);
  client.sendMessage(
    parent,
    `call task test_reload_writer hold reply ${release}`,
  );
  const holder = await client.waitFor("second child", () =>
    client.childTids(parent, "subtask").find((tid) => tid !== peer),
  );
  await client.waitFor(
    "second child is in its held turn",
    () => markerTimes(join(wsDir, `${release}.interval`)).length === 1,
  );
  return { parent, peer, holder, release };
}

/** Wait until the parent is done with the results of both its children. */
async function waitForBothBatches(
  client: HarnessClient,
  agentType: AgentType,
  parent: number,
) {
  await client.waitForTurnIdle(parent, (task) => {
    if (agentType !== "agy") return task.status === "alive";
    // agy's Task returned at once, so each result wakes the idle parent.
    const wake = client.systemMessages(task, batchResult)[1];
    return (
      wake !== undefined &&
      task.messages
        .slice(task.messages.indexOf(wake) + 1)
        .some((message) => message.type === "assistant")
    );
  });
}

/** Start a turn of the idle parent that holds the worktree until released. */
async function holdByParent(
  client: HarnessClient,
  parent: number,
  release: string,
) {
  const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
  client.sendMessage(parent, `hold reply ${release}`);
  await waitForLog(
    client,
    new RegExp(`worktree-lock adopt k=${parent} tid=${parent} `),
    cursor,
  );
}

harnessTest(
  "keeps a live writer's grant across a read-only reload until its turn ends",
  { backendLogPath: backendLog },
  async ({ client, agentType, backend }) => {
    await reloadReadOnly(client, "test_reload_writer", false);
    const { parent, peer, holder, release } = await heldReloadWriter(
      client,
      agentType,
      backend.wsDir,
    );
    // The peer's first launch was granted too, so look past it.
    const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
    const parked = new RegExp(`worktree-lock grant k=${parent} tid=${peer} `);
    const asker = await askFromOutside(client, agentType, backend.wsDir, peer);
    await waitForLog(
      client,
      new RegExp(`worktree-lock queue k=${parent} tid=${peer} `),
    );

    await reloadReadOnly(client, "test_reload_writer", true);
    assert.equal(
      logLine(new RegExp(`worktree-lock release k=${parent} tid=${holder} `)),
      -1,
      lockLog(),
    );
    assert.equal(logLine(parked, cursor), -1, lockLog());
    assert.ok(client.tasks.get(holder)?.isProcessing);

    writeFileSync(join(backend.wsDir, release), "");
    const { index } = await waitForLog(client, parked, cursor);
    const released = logLine(
      new RegExp(`worktree-lock release k=${parent} tid=${holder} `),
    );
    assert.ok(released >= 0 && released < index, lockLog());
    await waitForAnswer(client, asker);
    await waitForEnded(client, holder, "completed");
    await client.waitForTurnIdle(asker);

    // The next launch is read-only: it runs beside a writer without queuing.
    await waitForBothBatches(client, agentType, parent);
    const parentRelease = "reload-parent.release";
    await holdByParent(client, parent, parentRelease);
    const nextLaunch = readFileSync(backendLog, "utf8").split("\n").length - 1;
    const nextAsker = await askFromOutside(
      client,
      agentType,
      backend.wsDir,
      holder,
    );
    await waitForAnswer(client, nextAsker);
    assert.ok(client.tasks.get(parent)?.isProcessing);
    assert.equal(
      logLine(
        new RegExp(`worktree-lock (queue|grant) k=${parent} tid=${holder} `),
        nextLaunch,
      ),
      -1,
      lockLog(),
    );
    writeFileSync(join(backend.wsDir, parentRelease), "");
    await client.waitForTurnIdle(parent);
    await client.waitForTurnIdle(nextAsker);
  },
);

harnessTest(
  "keeps a live read-only task out of the lock across a writable reload",
  { backendLogPath: backendLog },
  async ({ client, agentType, backend }) => {
    await reloadReadOnly(client, "test_reload_writer", true);
    const { parent, peer, holder, release } = await heldReloadWriter(
      client,
      agentType,
      backend.wsDir,
    );

    await reloadReadOnly(client, "test_reload_writer", false);
    const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
    const asker = await askFromOutside(client, agentType, backend.wsDir, peer);
    // The live task holds nothing, so the writer is admitted beside it.
    await waitForLog(
      client,
      new RegExp(`worktree-lock grant k=${parent} tid=${peer} `),
      cursor,
    );
    assert.ok(client.tasks.get(holder)?.isProcessing);
    assert.equal(
      logLine(
        new RegExp(
          `worktree-lock (adopt|queue|grant|unadmitted)( k=${parent})? tid=${holder} `,
        ),
      ),
      -1,
      lockLog(),
    );
    await waitForAnswer(client, asker);
    writeFileSync(join(backend.wsDir, release), "");
    await waitForEnded(client, holder, "completed");
    await client.waitForTurnIdle(asker);

    // The next launch is a writer: its mail waits for the worktree.
    await waitForBothBatches(client, agentType, parent);
    const parentRelease = "reload-parent.release";
    await holdByParent(client, parent, parentRelease);
    const nextAsker = await askFromOutside(
      client,
      agentType,
      backend.wsDir,
      holder,
    );
    await waitForLog(
      client,
      new RegExp(`worktree-lock queue k=${parent} tid=${holder} `),
    );
    writeFileSync(join(backend.wsDir, parentRelease), "");
    await waitForLog(
      client,
      new RegExp(`worktree-lock grant k=${parent} tid=${holder} `),
    );
    await waitForAnswer(client, nextAsker);
    await client.waitForTurnIdle(parent);
    await client.waitForTurnIdle(nextAsker);
  },
);

// Copilot and OpenCode are the drivers that gate a native tool.
harnessTest(
  "gates a live writer's native tool after a read-only reload until relaunch",
  {
    only: ["copilot", "opencode"],
    because: "Copilot and OpenCode ask CyDo to allow covered native tools",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const { parent, child } = await finishedSharedWriter(client, agentType);
    await waitForEnded(client, child);
    const write = (path: string) =>
      agentType === "copilot"
        ? `use builtin create ${path}`
        : `run command touch '${path}'`;
    async function resumeChild() {
      client.resumeTask(child);
      await client.waitFor(
        "child resumed",
        () => client.tasks.get(child)?.alive,
      );
    }
    await resumeChild();
    const release = "reload-gate.release";
    await holdByParent(client, parent, release);

    await reloadReadOnly(client, "test_shared_writer", true);
    const liveMarker = join(backend.wsDir, "live-tool.marker");
    client.sendMessage(child, write(liveMarker));
    const [item] = await waitForHeld(client, child, 1);
    assert.equal(existsSync(liveMarker), false);
    writeFileSync(join(backend.wsDir, release), "");
    await waitForLog(client, new RegExp(`item=${item} admitted`));
    await client.waitFor("held tool ran", () => existsSync(liveMarker));
    await client.waitForTurnIdle(child);

    client.closeStdin(child);
    await waitForEnded(client, child);
    const nextRelease = "reload-gate-next.release";
    await holdByParent(client, parent, nextRelease);
    await resumeChild();
    const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
    const nextMarker = join(backend.wsDir, "next-launch-tool.marker");
    client.sendMessage(child, write(nextMarker));
    await client.waitFor("read-only launch's tool ran", () =>
      existsSync(nextMarker),
    );
    assert.ok(client.tasks.get(parent)?.isProcessing);
    assert.equal(
      logLine(new RegExp(`tool-gate tid=${child} .* held `), cursor),
      -1,
      lockLog(),
    );
    writeFileSync(join(backend.wsDir, nextRelease), "");
    await client.waitForTurnIdle(child);
    await client.waitForTurnIdle(parent);
  },
);

harnessTest(
  "releases the predecessor before granting its writer Handoff successor",
  { backendLogPath: backendLog },
  async ({ client, agentType }) => {
    const projectConfig = join(workspace, ".cydo");
    mkdirSync(projectConfig, { recursive: true });
    writeFileSync(
      join(projectConfig, "task-types.yaml"),
      `task_types:
  isolated:
    creatable_tasks:
      test_handoff:
        worktree: inherit
        prompt_template: prompts/blank.md
  test_handoff:
    read_only: false
    continuations:
      done:
        task_type: blank
        prompt_template: prompts/blank.md
`,
    );
    const parent = await client.createTask(
      agentType,
      "call task test_handoff call handoff done handoff-writer-done",
      "isolated",
    );
    const predecessor = await onlyChild(client, parent);
    const successor = await client.waitFor(
      "Handoff successor created",
      () => client.childTids(predecessor, "continuation")[0],
    );
    const granted = await waitForLog(
      client,
      new RegExp(
        `worktree-lock grant k=${parent} tid=${successor} origin=successor`,
      ),
    );
    const released = logLine(
      new RegExp(`worktree-lock release k=${parent} tid=${predecessor} `),
    );
    assert.ok(released >= 0 && released < granted.index, lockLog());
    await client.waitForTurnIdle(
      successor,
      (task) => task.status === "completed",
    );
  },
);

for (const noResume of [false, true]) {
  harnessTest(
    `recovers queued exit checks and one batch result after restart${noResume ? " with no resume" : ""}`,
    {
      except: ["opencode"],
      because:
        "the parent backgrounds its waiting Task call before starting the held turn",
      backendLogPath: backendLog,
    },
    async ({ client, agentType, backend }) => {
      await reloadReadOnly(client, "test_shared_writer", true);
      const release = "first-activity.release";
      const parent = await client.createTask(
        agentType,
        `call task test_shared_writer hold reply ${release}`,
        "isolated",
      );
      const child = await onlyChild(client, parent);
      await client.waitFor(
        "child has a held text turn",
        () =>
          markerTimes(join(backend.wsDir, `${release}.interval`)).length === 1,
      );
      if (agentType !== "agy") await backgroundTaskCall(client, parent, 0);
      await client.waitForTurnIdle(parent);

      // The child keeps its read-only mode until it exits. Its exit
      // checks use the new writer definition after the session is unmapped.
      const holderRelease = "restart-exit-holder.release";
      const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
      client.sendMessage(parent, `hold reply ${holderRelease}`);
      await waitForLog(
        client,
        new RegExp(`worktree-lock adopt k=${parent} tid=${parent} `),
        cursor,
      );
      await reloadReadOnly(client, "test_shared_writer", false);
      writeFileSync(join(backend.wsDir, release), "");
      await waitForLog(
        client,
        new RegExp(
          `worktree-lock queue k=${parent} tid=${child} origin=exit-checks`,
        ),
        cursor,
      );
      assert.equal(client.systemMessages(parent, batchResult).length, 0);

      client.disconnect();
      await backend.restart(noResume ? ["server", "--no-resume-tasks"] : []);
      writeFileSync(join(backend.wsDir, holderRelease), "");
      await client.reconnect();
      if (noResume) {
        await client.waitFor(
          "both in-flight writers are paused",
          () =>
            client.tasks.get(parent)?.paused && client.tasks.get(child)?.paused,
        );
        client.send({ type: "unpause", tid: parent });
        client.send({ type: "unpause", tid: child });
      }
      await waitForLog(
        client,
        new RegExp(
          `worktree-lock grant k=${parent} tid=${child} origin=restart`,
        ),
      );
      await client.waitForTurnIdle(
        child,
        (task) => task.status === "completed",
      );
      await client.waitFor(
        "batch after the resumed child settles",
        () => client.systemMessages(parent, batchResult).length === 1,
      );
      await client.waitForTurnIdle(parent);
      await client.reloadHistory(parent);
      const results = client.systemMessages(parent, batchResult);
      assert.equal(results.length, 1);
      assert.match(JSON.stringify(results[0]), /held-reply-done/);
    },
  );
}

// These are the drivers that gate a native tool before execution.
const interruptGateOptions = {
  only: ["copilot", "opencode"],
  because: "Copilot and OpenCode ask CyDo to allow covered native tools",
  backendLogPath: backendLog,
} satisfies Parameters<typeof harnessTest>[1];

harnessTest(
  "Interrupt denies a held native tool and the next turn can use the gate",
  interruptGateOptions,
  async ({ client, agentType, backend }) => {
    const release = "interrupt-holder.release";
    const { parent, child } = await finishedSharedWriter(client, agentType);
    await waitForEnded(client, child);
    const cursor = readFileSync(backendLog, "utf8").split("\n").length - 1;
    client.sendMessage(parent, `hold reply ${release}`);
    await waitForLog(
      client,
      new RegExp(`worktree-lock adopt k=${parent} tid=${parent} `),
      cursor,
    );
    const interruptedMarker = join(backend.wsDir, "interrupted-tool.marker");
    const nextMarker = join(backend.wsDir, "next-tool.marker");

    const write = (path: string) =>
      agentType === "copilot"
        ? `use builtin create ${path}`
        : `run command touch '${path}'`;

    client.sendMessage(child, write(interruptedMarker));
    const [interrupted] = await waitForHeld(client, child, 1);
    client.send({ type: "interrupt", tid: child });
    await waitForLog(client, new RegExp(`item=${interrupted} denied`));
    await client.waitForTurnIdle(child);
    assert.ok(client.tasks.get(parent)?.isProcessing);
    assert.equal(existsSync(interruptedMarker), false);

    client.sendMessage(child, write(nextMarker));
    const items = await waitForHeld(client, child, 2);
    const next = items.find((item) => item !== interrupted);
    assert.ok(next);
    writeFileSync(join(backend.wsDir, release), "");
    await waitForLog(client, new RegExp(`item=${next} admitted`));
    await client.waitFor("new turn's tool ran", () => existsSync(nextMarker));
    await client.waitForTurnIdle(child);
    assert.equal(existsSync(interruptedMarker), false);
  },
);

harnessTest(
  "Interrupt releases a native tool's grant once the running tool settles",
  {
    only: ["opencode"],
    because: "OpenCode can hold an admitted native shell tool in the sandbox",
    backendLogPath: backendLog,
  },
  async ({ client, agentType, backend }) => {
    const { parent, child } = await finishedSharedWriter(client, agentType);
    await waitForEnded(client, child);
    const held = join(backend.wsDir, "running-tool.marker");
    const release = join(backend.wsDir, "running-tool.release");
    const after = join(backend.wsDir, "after-interrupt.marker");
    const previouslyLogged =
      readFileSync(backendLog, "utf8").split("\n").length - 1;

    client.sendMessage(
      parent,
      `run command touch '${held}' && while [ ! -f '${release}' ]; do sleep 0.1; done`,
    );
    await client.waitFor("admitted shell is running", () => existsSync(held));
    const { index } = await waitForLog(
      client,
      new RegExp(`tool-gate tid=${parent} owner=${parent} item=\\S+ admitted`),
      previouslyLogged,
    );
    const admission = readFileSync(backendLog, "utf8").split("\n")[index];
    assert.ok(admission);
    const runningItem = /item=(\S+) admitted/.exec(admission)?.[1];
    assert.ok(runningItem);
    try {
      client.sendMessage(child, `run command touch '${after}'`);
      const [next] = await waitForHeld(client, child, 1);
      client.send({ type: "interrupt", tid: parent });
      const settled = await waitForLog(
        client,
        new RegExp(`item=${runningItem} settled`),
      );
      const admitted = await waitForLog(
        client,
        new RegExp(`item=${next} admitted`),
      );
      assert.ok(settled.index < admitted.index, lockLog());
      await client.waitFor("the peer's tool ran", () => existsSync(after));
    } finally {
      writeFileSync(release, "");
    }
    await client.waitForTurnIdle(parent);
  },
);
