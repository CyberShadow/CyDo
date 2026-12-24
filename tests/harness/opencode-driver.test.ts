import { admits } from "../../web/src/taskProjections";
import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { h } from "preact";
import renderToString from "preact-render-to-string";
import { AgentPicker } from "../../web/src/components/AgentPicker";
import type { UnconfirmedUserEventEnvelope } from "../../web/src/generated/protocol";
import { HarnessClient } from "../../web/src/headless/client";
import { expect, ProbeView } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type {
  ItemStartedEvent,
  TaskEventEnvelope,
} from "../../web/src/protocol";
import {
  extractResultText,
  getCydoTaskResultItems,
} from "../../web/src/toolResultFields";
import { blockedCommand } from "../lib/blocked-command";
import { writeTestConfig } from "../lib/config";
import {
  expectSealedPromptReturn,
  harnessTest,
  sealTaskMessage,
} from "../lib/harness";
import { rawSource } from "../lib/raw-source";
import { toolResult } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";

const agent = "opencode";
const workspace = "/tmp/cydo-test-workspace";
const config = `default_agent: opencode
workspaces:
  local:
    root: ${workspace}
agents:
  opencode:
    driver: opencode
    model_aliases:
      large: {model: anthropic/claude-opus-4-6, effort: high}
      small: {model: anthropic/claude-sonnet-4-6, effort: low}
`;

type Request = {
  userText: string | null;
  model: string;
  effort: string | null;
  tools: { name: string }[];
  messages: {
    role: string;
    content:
      | string
      | { type: string; text?: string; tool_use_id?: string; id?: string }[];
  }[];
};

function providerRequest(client: HarnessClient, prompt: string) {
  return client.waitFor(`OpenCode provider request for ${prompt}`, () => {
    return readMockCapture<Request>("anthropic").find(
      (request) => request.tools.length && request.userText?.includes(prompt),
    );
  });
}

function events(
  client: HarnessClient,
  tid: number,
  cursor = 0,
  end = client.frames.length,
) {
  return client.frames
    .slice(cursor, end)
    .flatMap((frame) =>
      "event" in frame && frame.tid === tid ? [frame.event] : [],
    );
}

function results(client: HarnessClient, tid: number) {
  return events(client, tid).filter((event) => event.type === "turn/result");
}

function acceptedReceiptFrames(
  client: HarnessClient,
  tid: number,
  correlation: string,
) {
  return (
    client.rawFrames as readonly (
      | TaskEventEnvelope
      | UnconfirmedUserEventEnvelope
    )[]
  ).flatMap((frame, index) =>
    frame.tid === tid &&
    "unconfirmedUserEvent" in frame &&
    frame.correlation_id === correlation &&
    frame.agent_acked === true
      ? [index]
      : [],
  );
}

function userEchoes(
  client: HarnessClient,
  tid: number,
  text: string,
  cursor = 0,
) {
  return events(client, tid, cursor).filter(
    (event): event is ItemStartedEvent =>
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      event.text === text,
  );
}

function consumption(client: HarnessClient, tid: number, uuid: string) {
  return events(client, tid).flatMap((event) =>
    event.type === "user_message/consumed" && event.uuid === uuid
      ? [event.consumed_as]
      : [],
  );
}

async function waitForExit(client: HarnessClient, tid: number, cursor = 0) {
  const deadline = performance.now() + 10_000;
  await client.waitFor("OpenCode exits after End", () => {
    if (
      client.tasks.get(tid)?.alive === false &&
      events(client, tid, cursor).some((event) => event.type === "process/exit")
    )
      return true;
    assert.ok(performance.now() < deadline, "OpenCode stayed alive after End");
    return false;
  });
  assert.deepEqual(
    events(client, tid, cursor).flatMap((event) =>
      event.type === "process/exit" ? [event.code] : [],
    ),
    [0],
    client.tasks.get(tid)?.error,
  );
}

async function reply(client: HarnessClient, tid: number, text: string) {
  return (await taskView(client, tid))
    .locator('[data-testid="assistant-text"]')
    .getByText(text, { exact: true });
}

async function settledReply(client: HarnessClient, tid: number, text: string) {
  await expect(await reply(client, tid, text)).toBeVisible();
  await client.waitForTurnIdle(tid);
}

function shellResult(client: HarnessClient, tid: number, command: string) {
  return client.waitFor(
    `OpenCode shell result for ${command}`,
    () =>
      client
        .toolBlocks(tid, "opencode/shell")
        .find(
          (block) =>
            (block.input as { command?: string } | undefined)?.command ===
              command && block.result,
        )?.result,
  );
}

// OpenCode only: exercises the native text and execution events and the native tool list.
harnessTest(
  "renders a completed text turn with native subagents denied",
  {
    only: ["opencode"],
    because: "Checks OpenCode execution events and native tool availability.",
  },
  async ({ client }) => {
    const prompt = 'reply with "OpenCode text turn"';
    const tid = await client.createTask(agent, prompt);
    await settledReply(client, tid, "OpenCode text turn");
    assert.deepEqual(
      results(client, tid).map((result) => result.end_reason),
      ["completed"],
    );
    const request = await providerRequest(client, prompt);
    assert.ok(request.tools.some(({ name }) => name === "shell"));
    assert.ok(!request.tools.some(({ name }) => name === "subagent"));
  },
);

// OpenCode only: authenticates the native lease through the renderer's env-only wrapper.
harnessTest(
  "authenticates with only environment isolation enabled",
  {
    only: ["opencode"],
    because:
      "Checks that OpenCode lease settings survive the env-only wrapper.",
    cydoConfig: config.replace(
      "    driver: opencode",
      `    driver: opencode
    sandbox:
      isolate_filesystem: false
      isolate_processes: false
      isolate_environment: true
      env:
        OPENCODE_PASSWORD: stale-configured-password
        OPENCODE_CONFIG_CONTENT: '{}'`,
    ),
  },
  async ({ client }) => {
    const text = "OpenCode env-only lease authenticated";
    const prompt = `reply with "${text}"`;
    const tid = await client.createTask(agent, prompt);
    // Session creation and prompt admission both require an authenticated 200.
    await settledReply(client, tid, text);
    assert.deepEqual(
      results(client, tid).map((result) => result.end_reason),
      ["completed"],
    );
  },
);

// OpenCode only: checks the native shell input and terminal result translation.
harnessTest(
  "renders a completed native shell call",
  {
    only: ["opencode"],
    because: "Checks OpenCode native shell result translation.",
  },
  async ({ client }) => {
    const command = "printf '%s-%s\\n' opencode shell";
    const tid = await client.createTask(agent, `run command ${command}`);
    const result = await shellResult(client, tid, command);
    assert.equal(result.isError ?? false, false);
    assert.match(extractResultText(result.content) ?? "", /opencode-shell/);
    const view = await taskView(client, tid);
    const tool = view.locator(".tool-call", {
      has: view.locator(".tool-name", { hasText: /^shell$/ }),
    });
    await expect(tool).toBeVisible();
    await expect(tool.locator('[data-testid="tool-result"]')).toBeVisible();
    await client.waitForTurnIdle(tid);
  },
);

// OpenCode only: uses a direct MCP tool exposed by the native server.
harnessTest(
  "renders the result of an uncorrelated CyDo Ask call",
  {
    only: ["opencode"],
    because: "Checks OpenCode's direct MCP bridge without call correlation.",
  },
  async ({ client }) => {
    const question = "opencode-mcp-question";
    const parent = await client.createTask(
      agent,
      `call task research call ask ${question}`,
    );
    const pending = await client.waitFor("CyDo receives the MCP question", () =>
      client
        .toolBlocks(parent, "cydo:Task")
        .flatMap(
          (block) =>
            (getCydoTaskResultItems(block.result) ?? []) as {
              status: string;
              message?: string;
              qid?: number;
              tid?: number;
            }[],
        )
        .find(
          (item) => item.status === "question" && item.message === question,
        ),
    );
    const { qid, tid: child } = pending;
    assert.ok(qid && child);
    await client.waitForTurnIdle(parent);
    client.sendMessage(parent, `call answer ${qid} opencode-mcp-answer`);
    await expect(
      toolResult(await taskView(client, child), "Ask"),
    ).toContainText("opencode-mcp-answer");
  },
);

// OpenCode only: native inbox admission and delivery straddle the held shell.
harnessTest(
  "consumes a steer in the same execution after the shell result",
  {
    only: ["opencode"],
    because: "Checks OpenCode inbox ordering during native execution.",
  },
  async ({ client, backend }) => {
    const command = blockedCommand(backend.wsDir, "opencode-steer");
    const tid = await client.createTask(agent, command.prompt);
    const steer = 'reply with "OpenCode steer arrived"';
    let uuid: string;
    let correlation: string;
    try {
      await command.waitForStart(client);
      correlation = client.sendMessage(tid, steer);
      const echo = await client.waitForOne(
        "OpenCode echoes the steer while the shell is held",
        () => userEchoes(client, tid, steer),
      );
      assert.equal(echo.correlation_id, correlation);
      assert.ok(echo.uuid);
      uuid = echo.uuid;
      assert.deepEqual(consumption(client, tid, uuid), []);
      assert.equal(results(client, tid).length, 0);
    } finally {
      command.release();
    }
    await settledReply(client, tid, "OpenCode steer arrived");
    assert.deepEqual(consumption(client, tid, uuid), ["steering"]);
    assert.equal(userEchoes(client, tid, steer).length, 1);
    const receipts = acceptedReceiptFrames(client, tid, correlation);
    assert.equal(receipts.length, 1);
    const raw = client.rawFrames as readonly TaskEventEnvelope[];
    const echoIndex = raw.findIndex(
      (frame) =>
        frame.tid === tid &&
        frame.event?.type === "item/started" &&
        frame.event.uuid === uuid,
    );
    const consumedIndex = raw.findIndex(
      (frame) =>
        frame.tid === tid &&
        frame.event?.type === "user_message/consumed" &&
        frame.event.uuid === uuid,
    );
    assert.ok(
      receipts[0]! < echoIndex && echoIndex < consumedIndex,
      `Expected receipt, echo, then consumption; got indices ${receipts[0]}, ${echoIndex}, ${consumedIndex}`,
    );
    assert.deepEqual(
      results(client, tid).map((result) => result.end_reason),
      ["completed"],
    );

    const request = await providerRequest(client, steer);
    const blocks = request.messages.flatMap(({ content }) =>
      typeof content === "string" ? [{ type: "text", text: content }] : content,
    );
    const call = blocks.findIndex((block) => block.type === "tool_use");
    const result = blocks.findIndex((block) => block.type === "tool_result");
    const user = blocks.findIndex(
      (block) => block.type === "text" && block.text?.includes(steer),
    );
    assert.ok(
      call >= 0 && result > call && user > result,
      "The model sees the tool result before the steer",
    );
  },
);

// OpenCode only: EOF leaves a running execution and its native steer intact.
harnessTest(
  "finishes the running turn and consumes its admitted steer before End exits",
  {
    only: ["opencode"],
    because: "Checks that OpenCode drains the current native turn on EOF.",
  },
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "opencode-end-steer");
    const tid = await client.createTask(agent, held.prompt);
    const steer = 'reply with "OpenCode steer before End"';
    try {
      await held.waitForStart(client);
      const correlation = client.sendMessage(tid, steer);
      const echo = await client.waitForOne("admitted steer echo", () =>
        userEchoes(client, tid, steer),
      );
      assert.ok(echo.uuid);
      assert.equal(echo.correlation_id, correlation);
      const endCursor = client.frames.length;
      client.closeStdin(tid);
      client["send"]({ type: "request_task_settings", tid });
      await client.waitFor(
        "End reaches the backend while the turn still runs",
        () =>
          client.frames
            .slice(endCursor)
            .some(
              (frame) =>
                "type" in frame &&
                frame.type === "task_settings" &&
                frame.tid === tid,
            ),
      );
      assert.ok(client.tasks.get(tid)?.alive);
      assert.deepEqual(results(client, tid), []);
      assert.deepEqual(consumption(client, tid, echo.uuid), []);

      held.release();
      await waitForExit(client, tid);
      assert.deepEqual(
        results(client, tid).map((result) => result.end_reason),
        ["completed"],
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), ["steering"]);
    } finally {
      held.release();
    }
  },
);

const admissionWrapper = join(workspace, "opencode-admission-wrapper");

function installAdmissionRelay(
  directory: string,
  promptMarker: string,
  holdMode = "admission",
) {
  const executable = execFileSync("sh", ["-c", "command -v opencode"], {
    encoding: "utf8",
  }).trim();
  const bash = execFileSync("sh", ["-c", "command -v bash"], {
    encoding: "utf8",
  }).trim();
  const relay = join(directory, "opencode-admission-relay.mjs");
  writeFileSync(relay, readFileSync("opencode-admission-relay.mjs"));
  writeFileSync(
    admissionWrapper,
    `#!${bash}
if [[ "$1" == serve && "$OPENCODE_CONFIG_CONTENT" == *instructions* ]]; then
  exec '${process.execPath}' '${relay}' '${executable}' '${directory}' '${promptMarker}' '${holdMode}' "$@"
fi
exec '${executable}' "$@"
`,
    { mode: 0o700 },
  );
  const ready = join(directory, "admission-upstream");
  const release = join(directory, "admission-release");
  const completed = join(directory, "admission-completed-turns");
  return {
    waitForResponse: (client: HarnessClient) =>
      client.waitFor(
        "native prompt response held by relay",
        () => existsSync(ready) && readFileSync(ready, "utf8"),
      ),
    waitForNativeTurns: (client: HarnessClient, turns: number) =>
      client.waitFor(
        `relay sees ${turns} native terminals during the receipt hold`,
        () =>
          existsSync(completed) &&
          Number(readFileSync(completed, "utf8")) === turns,
      ),
    waitForExecutionHeld: (client: HarnessClient) =>
      client.waitFor("native execution frames held by relay", () =>
        existsSync(join(directory, "execution-held")),
      ),
    waitForEofSnapshot: (client: HarnessClient) =>
      client.waitFor("EOF history snapshot forwarded while SSE is held", () => {
        const path = join(directory, "eof-snapshot");
        return existsSync(path) && readFileSync(path, "utf8") === "200";
      }),
    release: () => writeFileSync(release, ""),
  };
}

// OpenCode only: closes the native HTTP lease during a subscribed history reload.
harnessTest(
  "preserves subscribed child history across owner End during a native read",
  {
    only: ["opencode"],
    because: "Holds a child message page on the owner's OpenCode lease.",
    backendEnv: { CYDO_OPENCODE_BIN: admissionWrapper },
  },
  async ({ client, backend }) => {
    const relay = installAdmissionRelay(backend.wsDir, "", "history");
    const text = "durable child reply after owner End";
    const owner = await client.createTask(
      agent,
      `spawn task reply with "${text}"`,
      "blank",
    );
    const child = await client.waitForOne("OpenCode child task", () =>
      [...client.tasks.values()].filter(
        (task) =>
          task.parentTid === owner && task.resourceKind === "opencode_session",
      ),
    );
    const tid = child.tid;
    assert.ok(tid);
    await settledReply(client, owner, "parent wake reply");
    await expect(await reply(client, tid, text)).toHaveCount(1);
    client.closeStdin(owner);
    await client.waitFor(
      "first owner lease closes",
      () => client.tasks.get(owner)?.alive === false,
    );
    const releaseAutomaticReloads = client.holdHistoryReloads(tid);
    client.resumeTask(owner);
    await client.waitFor(
      "child attaches to the reopened owner",
      () => admits(client.tasks.get(tid), "send"),
    );
    const read = client.reloadHistory(tid);
    // Observe both outcomes immediately, including rejection before End settles.
    let settled = false;
    const outcome = read
      .then(
        (task) => ({ task }),
        (error: unknown) => ({ error }),
      )
      .finally(() => {
        settled = true;
      });
    try {
      const deadline = performance.now() + 20_000;
      await client.waitFor("native child history response held", () => {
        const path = join(backend.wsDir, "history-held");
        if (existsSync(path)) return readFileSync(path, "utf8") === "200";
        assert.ok(
          performance.now() < deadline,
          "native history request did not reach the relay",
        );
        return false;
      });
      assert.equal(settled, false);
      const start = client.frames.length;
      client.closeStdin(owner);
      await client.waitFor(
        "owner lease closes",
        () => client.tasks.get(owner)?.alive === false,
      );
      const result = await outcome;
      if ("error" in result) throw result.error;
      assert.ok(result.task.historyLoaded);
      assert.deepEqual(
        events(client, tid, start).filter(
          (event) => event.type === "cydo/task_diagnostic",
        ),
        [],
      );
      await expect(await reply(client, tid, text)).toHaveCount(1);
    } finally {
      relay.release();
      releaseAutomaticReloads();
    }
  },
);

// OpenCode only: the relay gates the response from its native HTTP prompt endpoint.
harnessTest(
  "accepts a steer whose native HTTP admission arrives after two Ends",
  {
    only: ["opencode"],
    because: "Checks late native HTTP admission racing with OpenCode shutdown.",
    backendEnv: { CYDO_OPENCODE_BIN: admissionWrapper },
  },
  async ({ client, backend }) => {
    const relay = installAdmissionRelay(
      backend.wsDir,
      "OpenCode late admission steer",
    );
    const held = blockedCommand(backend.wsDir, "opencode-late-admission");
    const tid = await client.createTask(agent, held.prompt);
    const steer = 'reply with "OpenCode late admission steer"';
    try {
      await held.waitForStart(client);
      const correlation = sealTaskMessage(client, tid, steer);
      assert.equal(await relay.waitForResponse(client), "200");
      client.closeStdin(tid);
      client.closeStdin(tid);
      const cursor = client.frames.length;
      client["send"]({ type: "request_task_settings", tid });
      await client.waitFor("backend handles a command after both Ends", () =>
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_settings" &&
              frame.tid === tid,
          ),
      );
      assert.deepEqual(acceptedReceiptFrames(client, tid, correlation), []);
      assert.deepEqual(results(client, tid), []);
      relay.release();
      held.release();

      await waitForExit(client, tid);
      assert.deepEqual(
        results(client, tid).map((result) => result.end_reason),
        ["completed"],
      );
      const rejected = client.frames.filter(
        (frame) =>
          "type" in frame &&
          frame.type === "draft_updated" &&
          frame.tid === tid &&
          frame.op === "return" &&
          frame.prefix === steer,
      );
      assert.deepEqual(rejected, []);
      const receipts = acceptedReceiptFrames(client, tid, correlation);
      assert.equal(receipts.length, 1);
      const echoes = userEchoes(client, tid, steer);
      assert.equal(echoes.length, 1);
      const [echo] = echoes;
      assert.ok(echo?.uuid);
      assert.equal(echo.correlation_id, correlation);
      const echoIndex = (
        client.rawFrames as readonly TaskEventEnvelope[]
      ).findIndex(
        (frame) =>
          frame.tid === tid &&
          frame.event?.type === "item/started" &&
          frame.event.uuid === echo.uuid,
      );
      assert.ok(
        receipts[0]! < echoIndex,
        "Expected receipt before correlated echo",
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), ["steering"]);
    } finally {
      relay.release();
      held.release();
    }
  },
);

// OpenCode only: delays SSE independently of the real native EOF wait and history response.
harnessTest(
  "publishes the terminal when EOF history arrives before the live stream",
  {
    only: ["opencode"],
    because:
      "Checks the native terminal identity across separate HTTP and SSE connections.",
    backendEnv: { CYDO_OPENCODE_BIN: admissionWrapper },
  },
  async ({ client, backend }) => {
    const text = "verification-eof-fence";
    const prompt = `reply with "${text}"`;
    const relay = installAdmissionRelay(backend.wsDir, text, "sse");
    const tid = await client.createTask(agent, 'reply with "OpenCode ready"');
    await settledReply(client, tid, "OpenCode ready");
    try {
      const cursor = client.frames.length;
      const correlation = client.sendMessage(tid, prompt);
      await relay.waitForExecutionHeld(client);
      await client.waitFor(
        "receipt and canonical echo arrive before End",
        () =>
          acceptedReceiptFrames(client, tid, correlation).length === 1 &&
          userEchoes(client, tid, prompt, cursor).length === 1,
      );
      client.closeStdin(tid);
      client.closeStdin(tid);
      await relay.waitForEofSnapshot(client);
      assert.ok(client.tasks.get(tid)?.alive);
      assert.ok(
        !events(client, tid, cursor).some(
          (event) => event.type === "turn/result",
        ),
      );
      relay.release();
      await waitForExit(client, tid, cursor);
      const lifecycle = events(client, tid, cursor).filter(
        (event) =>
          event.type === "turn/result" || event.type === "process/exit",
      );
      assert.deepEqual(
        lifecycle.map((event) => event.type),
        ["turn/result", "process/exit"],
      );
      assert.ok(lifecycle[0]?.type === "turn/result");
      assert.equal(lifecycle[0].result, text);
    } finally {
      relay.release();
    }
  },
);

// OpenCode only: checks the execution interruption and subsequent native turn.
harnessTest(
  "interrupts a stalled request and accepts another turn",
  {
    only: ["opencode"],
    because:
      "Checks OpenCode interrupt during an outstanding provider request.",
  },
  async ({ client }) => {
    const prompt = "stall session before response headers";
    const tid = await client.createTask(agent, prompt);
    await providerRequest(client, prompt);
    client.interrupt(tid);
    await client.waitForTurnIdle(tid, () => results(client, tid).length > 0);
    assert.deepEqual(
      results(client, tid).map((result) => result.end_reason),
      ["interrupted"],
    );

    client.sendMessage(tid, 'reply with "OpenCode after interrupt"');
    await settledReply(client, tid, "OpenCode after interrupt");
    assert.deepEqual(
      results(client, tid).map((result) => result.end_reason),
      ["interrupted", "completed"],
    );
  },
);

function backgroundResult(
  item: TaskEventEnvelope["event"],
): item is ItemStartedEvent {
  return (
    item.type === "item/started" &&
    item.item_type === "user_message" &&
    item.is_synthetic === true &&
    item.text?.startsWith("<background-result") === true &&
    item.text.includes("\nbg-done\n")
  );
}

// OpenCode only: its native background shell starts an autonomous execution when released.
harnessTest(
  "settles the autonomous wake after a background shell completes",
  {
    only: ["opencode"],
    because: "Checks completion of OpenCode's native background wake.",
    backendEnv: { CYDO_OPENCODE_BIN: admissionWrapper },
  },
  async ({ client, backend }) => {
    // Pause needs a freezable systemd scope and would freeze the native server.
    // Hold the reminder receipt so OpenCode can run both turns while CyDo holds output.
    const reminder = "Background work still running";
    const relay = installAdmissionRelay(backend.wsDir, reminder);
    const gate = blockedCommand(backend.wsDir, "opencode-background");
    const command = `touch '${gate.started}' && until test -f '${gate.releasePath}'; do sleep 0.1; done; echo bg-done`;
    const parent = await client.createTask(
      agent,
      `call task research call ask start opencode background wake ${command}`,
    );
    const wakeReplyRelease = join(backend.wsDir, "opencode-wake-reply.release");
    const deliveries = () =>
      client
        .toolBlocks(parent, "cydo:Answer")
        .flatMap((block) => (block.result ? [block.result] : []));
    const text = "Background command finished: bg-done";
    try {
      const question = await client.waitFor(
        "question releases the parent carrier",
        () =>
          client
            .toolBlocks(parent, "cydo:Task")
            .flatMap(
              (block) =>
                (getCydoTaskResultItems(block.result) ?? []) as {
                  status: string;
                  qid?: number;
                  tid?: number;
                }[],
            )
            .find((item) => item.status === "question"),
      );
      assert.ok(question.qid && question.tid);
      const tid = question.tid;
      assert.deepEqual(client.childTids(parent, "subtask"), [tid]);
      client.sendMessage(parent, `call answer ${question.qid} proceed`);
      await gate.waitForStart(client);
      const carrier = await client.waitForOne("parent waits in Answer", () =>
        client.toolBlocks(parent, "cydo:Answer"),
      );
      assert.equal(await relay.waitForResponse(client), "200");
      assert.equal(deliveries().length, 0);
      assert.equal(events(client, tid).filter(backgroundResult).length, 0);
      assert.deepEqual(
        results(client, tid).map((result) => result.end_reason),
        ["completed"],
      );

      await relay.waitForNativeTurns(client, 1);
      gate.release();
      await providerRequest(client, "<background-result");
      const cursor = client.frames.length;
      assert.equal(deliveries().length, 0);
      relay.release();
      await client.waitFor(
        "wake starts while its provider reply is held",
        () => {
          const heldEvents = events(client, tid, cursor);
          const echo = heldEvents.findIndex(backgroundResult);
          return (
            client.tasks.get(tid)?.isProcessing &&
            echo >= 0 &&
            heldEvents
              .slice(echo + 1)
              .some((event) => event.type === "turn/working")
          );
        },
      );
      assert.equal(results(client, tid).length, 2);
      assert.equal(deliveries().length, 0);
      writeFileSync(wakeReplyRelease, "");

      await client.waitFor(
        "parent receives the final result",
        () => deliveries().length > 0,
      );
      await client.waitForTurnIdle(parent);
      assert.equal(deliveries().length, 1);
      const [delivery] = deliveries();
      assert.match(
        extractResultText(delivery?.content) ?? "",
        /Background command finished: bg-done/,
      );
      await settledReply(client, tid, text);
      assert.equal(client.systemMessages(tid, reminder).length, 1);
      await expect(await reply(client, tid, text)).toHaveCount(1);
      const wakeTerminal = client.frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result" &&
          frame.event.result === text,
      );
      const parentDelivery = client.frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "item/result" &&
          frame.event.item_id === carrier.itemId,
      );
      assert.ok(
        wakeTerminal >= 0 && parentDelivery > wakeTerminal,
        "the parent receives the batch after the wake turn ends",
      );
      // Completion can trigger a history reload, which replays the same rows.
      const live = events(client, tid, 0, wakeTerminal + 1);
      assert.deepEqual(
        live.flatMap((event) =>
          event.type === "turn/result" ? [event.end_reason] : [],
        ),
        ["completed", "completed", "completed"],
      );
      assert.equal(live.filter(backgroundResult).length, 1);
    } finally {
      writeFileSync(wakeReplyRelease, "");
      gate.release();
      relay.release();
    }
  },
);

// OpenCode only: an explicit Interrupt retires a wake without deleting its inbox row.
harnessTest(
  "keeps a parked steer through End and delivers it when a resumed prompt wakes OpenCode",
  {
    only: ["opencode"],
    because:
      "Checks read-only native inbox restoration and EOF with a parked steer.",
  },
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "opencode-parked-user-steer");
    const tid = await client.createTask(agent, held.prompt);
    const steer = 'reply with "OpenCode parked steer"';
    try {
      await held.waitForStart(client);
      const correlation = client.sendMessage(tid, steer);
      const echo = await client.waitForOne("admitted steer echo", () =>
        userEchoes(client, tid, steer),
      );
      assert.ok(echo.uuid);
      assert.equal(echo.correlation_id, correlation);
      client.interrupt(tid);
      await client.waitForTurnIdle(tid, () => results(client, tid).length > 0);
      assert.deepEqual(
        results(client, tid).map((result) => result.end_reason),
        ["interrupted"],
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), []);

      client.closeStdin(tid);
      await waitForExit(client, tid);
      assert.deepEqual(
        results(client, tid).map((result) => result.end_reason),
        ["interrupted"],
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), []);

      const restartCursor = client.frames.length;
      client.disconnect();
      await backend.crash();
      await backend.start();
      await client.reconnect();
      await client.reloadHistory(tid);
      client.resumeTask(tid);
      await client.waitFor(
        "resumed OpenCode input opens",
        () => client.tasks.get(tid)?.inputState === "ready",
      );
      const cursor = client.frames.length;
      assert.deepEqual(userEchoes(client, tid, steer, restartCursor), []);
      const prompt = 'reply with "OpenCode after parked steer"';
      client.sendMessage(tid, prompt);
      const request = await providerRequest(client, prompt);
      assert.match(JSON.stringify(request.messages), /OpenCode parked steer/);
      await settledReply(client, tid, "OpenCode after parked steer");
      const reappeared = await client.waitForOne(
        "parked steer delivered on resume",
        () => userEchoes(client, tid, steer, cursor),
      );
      assert.equal(reappeared.uuid, echo.uuid);
      assert.equal(reappeared.correlation_id, undefined);
      assert.ok(
        events(client, tid, cursor).some(
          (event) =>
            event.type === "user_message/consumed" &&
            event.uuid === echo.uuid &&
            (event.consumed_as === "turn_start" ||
              event.consumed_as === "steering"),
        ),
      );
    } finally {
      held.release();
    }
  },
);

// OpenCode can park admitted input when Interrupt retires its active turn.
harnessTest(
  "applies a model reload while an OpenCode steer is parked",
  {
    only: ["opencode"],
    because: "Exercises the native admitted inbox after an interrupt",
    cydoConfig: config,
  },
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "opencode-parked-model-reload");
    const tid = await client.createTask(agent, held.prompt, "blank");
    const steer = 'reply with "OpenCode parked during model reload"';
    try {
      await held.waitForStart(client);
      const initial = client.tasks.get(tid)?.liveModel;
      assert.equal(initial?.status, "synced");
      assert.equal(initial.model, "anthropic/claude-opus-4-6");
      const correlation = client.sendMessage(tid, steer);
      const echo = await client.waitForOne("admitted steer echo", () =>
        userEchoes(client, tid, steer),
      );
      assert.ok(echo.uuid);
      assert.equal(echo.correlation_id, correlation);
      client.interrupt(tid);
      await client.waitForTurnIdle(tid, () => results(client, tid).length > 0);
      assert.deepEqual(
        results(client, tid).map(({ end_reason }) => end_reason),
        ["interrupted"],
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), []);

      const model = "anthropic/claude-sonnet-4-6";
      writeTestConfig(
        "/tmp/playwright-home/.config/cydo/config.yaml",
        config.replace(
          "large: {model: anthropic/claude-opus-4-6, effort: high}",
          `large: {model: ${model}, effort: low}`,
        ),
      );
      await client.waitFor(
        "reload syncs before a prompt wakes the parked steer",
        () => {
          const live = client.tasks.get(tid)?.liveModel;
          return (
            live?.status === "synced" &&
            live.model === model &&
            live.effort === "low"
          );
        },
      );
      assert.deepEqual(consumption(client, tid, echo.uuid), []);

      const prompt = 'reply with "OpenCode wakes after model reload"';
      client.sendMessage(tid, prompt);
      const request = await providerRequest(client, prompt);
      assert.equal(request.model, "claude-sonnet-4-6");
      assert.equal(request.effort, "low");
      await settledReply(client, tid, "OpenCode wakes after model reload");
    } finally {
      held.release();
    }
  },
);

// OpenCode only: reads the native session history after an ungraceful backend exit.
harnessTest(
  "resumes after a backend crash with each earlier reply present once",
  {
    only: ["opencode"],
    because: "Checks persisted OpenCode history through the native server.",
  },
  async ({ client, backend }) => {
    const tid = await client.createTask(
      agent,
      'reply with "OpenCode before crash one"',
    );
    await settledReply(client, tid, "OpenCode before crash one");
    client.sendMessage(tid, 'reply with "OpenCode before crash two"');
    await settledReply(client, tid, "OpenCode before crash two");

    client.disconnect();
    await backend.crash();
    await backend.start();
    await client.reconnect();
    await client.reloadHistory(tid);
    client.resumeTask(tid);
    await client.waitFor(
      "OpenCode session resumed",
      () => client.tasks.get(tid)?.alive,
    );
    client.sendMessage(tid, 'reply with "OpenCode after crash"');
    await settledReply(client, tid, "OpenCode after crash");
    for (const text of [
      "OpenCode before crash one",
      "OpenCode before crash two",
    ])
      await expect(await reply(client, tid, text)).toHaveCount(1);
  },
);

for (const behavior of ["deny", "allow"] as const) {
  // OpenCode only: drives the native permission decision for a held shell action.
  harnessTest(
    `applies the CyDo ${behavior} decision to a shell permission prompt`,
    {
      only: ["opencode"],
      because: "Checks OpenCode native permission prompts and replies.",
      cydoConfig: config.replace(
        `    root: ${workspace}`,
        `    root: ${workspace}\n    permissions: {policy: ask, prompt_timeout: 3600}`,
      ),
    },
    async ({ client, backend }) => {
      const marker = join(backend.wsDir, "opencode-permission-marker");
      const command = `touch '${marker}'`;
      const tid = await client.createTask(agent, `run command ${command}`);
      const prompt = await client.waitFor(
        "OpenCode shell permission prompt",
        () => client.tasks.get(tid)?.pendingPermission ?? undefined,
      );
      assert.equal(existsSync(marker), false);
      client["send"]({
        type: "permission_prompt_response",
        correlation_id: crypto.randomUUID(),
        tid,
        tool_use_id: prompt.toolUseId,
        content: JSON.stringify({ behavior }),
      });
      const result = await shellResult(client, tid, command);
      assert.equal(result.isError ?? false, behavior === "deny");
      await client.waitForTurnIdle(tid, (task) => !task.pendingPermission);
      assert.equal(existsSync(marker), behavior === "allow");
    },
  );
}

// OpenCode only: verifies model and effort at launch, after a live switch, and after resume.
harnessTest(
  "applies explicit model and effort on launch and on a live switch",
  {
    only: ["opencode"],
    because: "Checks model selection through OpenCode's native model API.",
    cydoConfig: config,
  },
  async ({ client, backend }) => {
    const tid = await client.createDraftTask(
      agent,
      "Model selection",
      "local",
      workspace,
    );
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "large" })).error,
      undefined,
    );
    const first = 'reply with "OpenCode initial model"';
    client.sendMessage(tid, first);
    await settledReply(client, tid, "OpenCode initial model");
    const initial = await providerRequest(client, first);
    assert.deepEqual(
      [initial.model, initial.effort],
      ["claude-opus-4-6", "high"],
    );
    const cursor = client.frames.length;

    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "small" })).error,
      undefined,
    );
    await client.waitFor("saved model applies to OpenCode", () => {
      const live = client.tasks.get(tid)?.liveModel;
      return (
        live?.status === "synced" &&
        live.model === "anthropic/claude-sonnet-4-6" &&
        live.effort === "low"
      );
    });
    const second = 'reply with "OpenCode switched model"';
    client.sendMessage(tid, second);
    await settledReply(client, tid, "OpenCode switched model");
    const switched = await providerRequest(client, second);
    assert.deepEqual(
      [switched.model, switched.effort],
      ["claude-sonnet-4-6", "low"],
    );
    assert.ok(
      !client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "session/init",
        ),
      "Changing the model keeps the live session",
    );

    await endTask(client, tid);
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "large" })).error,
      undefined,
    );
    // Start with an empty backend history cache so the resumed driver supplies
    // the opening snapshot when the new client requests history.
    client.disconnect();
    await backend.crash();
    await backend.start();
    const resumedClient = new HarnessClient();
    try {
      await resumedClient.waitForTaskList();
      resumedClient.resumeTask(tid);
      await resumedClient.waitFor(
        "resumed OpenCode input opens",
        () => resumedClient.tasks.get(tid)?.inputState === "ready",
      );
      const historyCursor = resumedClient.frames.length;
      await resumedClient.reloadHistory(tid);
      const openings = resumedClient.frames
        .slice(historyCursor)
        .filter(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "session/init",
        );
      assert.equal(openings.length, 1);
      const [opening] = openings;
      assert.ok(
        opening && "event" in opening && opening.event.type === "session/init",
      );
      assert.equal(opening.event.model, "anthropic/claude-opus-4-6");
      assert.ok("seq" in opening && opening.seq !== undefined);
      const source = await rawSource(backend, tid, opening.seq);
      const model = {
        providerID: "anthropic",
        id: "claude-opus-4-6",
        variant: "high",
      };
      const records = (Array.isArray(source) ? source : [source]) as {
        type?: string;
        model?: typeof model;
        request?: { model?: typeof model };
        status?: number;
      }[];
      assert.ok(
        records.some((record) => {
          const selected =
            record.type === "model-switched"
              ? record.model
              : record.status === 204
                ? record.request?.model
                : undefined;
          return (
            selected?.providerID === model.providerID &&
            selected.id === model.id &&
            selected.variant === model.variant
          );
        }),
        `Opening source must identify the acknowledged Opus/high selection: ${JSON.stringify(source)}`,
      );
      const third = 'reply with "OpenCode resumed model"';
      resumedClient.sendMessage(tid, third);
      await settledReply(resumedClient, tid, "OpenCode resumed model");
      const resumed = await providerRequest(resumedClient, third);
      assert.deepEqual(
        [resumed.model, resumed.effort],
        ["claude-opus-4-6", "high"],
      );
      resumedClient.assertHealthy();
      assert.deepEqual(resumedClient.unknownAgentData(), []);
    } finally {
      resumedClient.close();
    }
  },
);

// OpenCode learns the pinned profile's default model from native step output.
harnessTest(
  "changes effort after saving the equivalent implicit OpenCode model",
  {
    only: ["opencode"],
    because:
      "Exercises effort-only changes on OpenCode's learned default model.",
    cydoConfig: config.replace(/    model_aliases:\n(?:      .*\n)+/, ""),
  },
  async ({ client }) => {
    const model = "anthropic/claude-sonnet-4-6";
    const tid = await client.createDraftTask(
      agent,
      "Learned default model effort",
      "local",
      workspace,
    );
    const first = 'reply with "OpenCode implicit model"';
    client.sendMessage(tid, first);
    await settledReply(client, tid, "OpenCode implicit model");
    const implicit = await providerRequest(client, first);
    assert.deepEqual(
      [implicit.model, implicit.effort],
      ["claude-sonnet-4-6", null],
    );

    const savedPhases = (cursor: number) =>
      client.frames
        .slice(cursor)
        .flatMap((frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.tid === tid &&
          frame.task.overrides?.model_class === model
            ? [frame.task.live_model?.status]
            : [],
        );

    const cursor = client.frames.length;
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: model })).error,
      undefined,
    );
    const saved = await client.waitFor(
      "saved explicit equivalent model is synced",
      () => {
        const task = client.tasks.get(tid);
        return task?.overrides?.model_class === model &&
          task.liveModel?.status === "synced"
          ? task
          : undefined;
      },
    );
    assert.equal(saved.liveModel?.model, "");
    assert.deepEqual(savedPhases(cursor), ["applying", "synced"]);

    assert.equal(
      (
        await client.setTaskOverrides(tid, {
          model_class: model,
          effort: "high",
        })
      ).error,
      undefined,
    );
    await client.waitFor(
      "saved high effort applies before the next prompt",
      () => {
        const live = client.tasks.get(tid)?.liveModel;
        assert.notEqual(live?.status, "refused", live?.reason);
        return live?.status === "synced" && live.effort === "high";
      },
    );
    const next = 'reply with "OpenCode high effort after implicit model"';
    client.sendMessage(tid, next);
    await settledReply(
      client,
      tid,
      "OpenCode high effort after implicit model",
    );
    const applied = await providerRequest(client, next);
    assert.deepEqual(
      [applied.model, applied.effort],
      ["claude-sonnet-4-6", "high"],
    );

    const reload = async (reloadedConfig: string, hasLarge: boolean) => {
      const reloadCursor = client.frames.length;
      writeTestConfig(
        "/tmp/playwright-home/.config/cydo/config.yaml",
        reloadedConfig,
      );
      await client.waitFor("reloaded large alias target", () =>
        client.frames
          .slice(reloadCursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "agents_list" &&
              frame.agents.some(
                ({ name, models }) =>
                  name === agent &&
                  models.some(
                    (choice) =>
                      choice.name === "large" &&
                      choice.model === (hasLarge ? model : "") &&
                      choice.effort === (hasLarge ? "high" : ""),
                  ),
              ),
          ),
      );
    };
    await reload(config.replace("anthropic/claude-opus-4-6", model), true);
    assert.equal(
      (
        await client.setTaskOverrides(tid, {
          model_class: "large",
          effort: "high",
        })
      ).error,
      undefined,
    );
    await client.waitFor("saved high-effort alias is synced", () => {
      const task = client.tasks.get(tid);
      return (
        task?.overrides?.model_class === "large" &&
        task.overrides.effort === "high" &&
        task.liveModel?.status === "synced" &&
        task.liveModel.effort === "high"
      );
    });

    await reload(config.replace(/^      large:.*\n/m, ""), false);
    const retired = await client.waitFor(
      "retired alias leaves the saved high effort pending",
      () => {
        const live = client.tasks.get(tid)?.liveModel;
        return live?.status === "refused" ? live : undefined;
      },
    );
    assert.deepEqual([retired.model, retired.effort], ["", "high"]);
    assert.deepEqual(retired.revert, { model_class: model, effort: "high" });

    const revertCursor = client.frames.length;
    assert.equal(
      (await client.setTaskOverrides(tid, retired.revert)).error,
      undefined,
    );
    await client.waitFor("concrete Revert target is saved and synced", () => {
      const task = client.tasks.get(tid);
      return (
        task?.overrides?.model_class === model &&
        task.overrides.effort === "high" &&
        task.liveModel?.status === "synced"
      );
    });
    assert.deepEqual(savedPhases(revertCursor), ["applying", "synced"]);
    assert.equal(client.tasks.get(tid)?.liveModel?.model, "");
    const afterRevert =
      'reply with "OpenCode effort after reverting the retired alias"';
    client.sendMessage(tid, afterRevert);
    await settledReply(
      client,
      tid,
      "OpenCode effort after reverting the retired alias",
    );
    const reverted = await providerRequest(client, afterRevert);
    assert.deepEqual(
      [reverted.model, reverted.effort],
      ["claude-sonnet-4-6", "high"],
    );
    assert.equal(client.tasks.get(tid)?.liveModel?.status, "synced");
  },
);

// OpenCode only: exercises the native default variant returned by session creation.
harnessTest(
  "switches explicit models without setting an effort",
  {
    only: ["opencode"],
    because: "Checks the default variant in OpenCode's native model API.",
    cydoConfig: config.replace(/, effort: (high|low)/g, ""),
  },
  async ({ client }) => {
    const tid = await client.createDraftTask(
      agent,
      "Default effort",
      "local",
      workspace,
    );
    for (const [alias, effort, model] of [
      ["large", null, "claude-opus-4-6"],
      ["small", null, "claude-sonnet-4-6"],
      ["large", "high", "claude-opus-4-6"],
      ["large", null, "claude-opus-4-6"],
      ["large", "high", "claude-opus-4-6"],
      ["small", null, "claude-sonnet-4-6"],
    ] as const) {
      const cursor = client.frames.length;
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class: alias, effort }))
          .error,
        undefined,
      );
      if (client.tasks.get(tid)?.alive) {
        await client.waitFor("saved OpenCode pair applies", () => {
          const live = client.tasks.get(tid)?.liveModel;
          return (
            live?.status === "synced" &&
            live.model === `anthropic/${model}` &&
            live.effort === (effort ?? "")
          );
        });
      }
      const text = `OpenCode default effort ${alias} ${cursor}`;
      const prompt = `reply with "${text}"`;
      client.sendMessage(tid, prompt);
      await settledReply(client, tid, text);
      const request = await providerRequest(client, prompt);
      assert.deepEqual([request.model, request.effort], [model, effort]);
    }
  },
);

// OpenCode only: covers the native wrapper on a directly exposed user MCP tool.
harnessTest(
  "accepts result metadata from a user MCP tool without a generic prefix",
  {
    only: ["opencode"],
    because:
      "OpenCode exposes direct user MCP tools without the generic prefix.",
    cydoConfig: config,
  },
  async ({ client, backend }) => {
    const script = join(backend.wsDir, "verify-form-mcp.mjs");
    writeFileSync(
      script,
      String.raw`
import { createInterface } from "node:readline";
const send = value => process.stdout.write(JSON.stringify({jsonrpc:"2.0", ...value}) + "\n");
let call;
for await (const line of createInterface({input: process.stdin})) {
  const {id, method, params, result} = JSON.parse(line);
  if (id === undefined) continue;
  if (method === "initialize") {
    send({id, result:{protocolVersion:params.protocolVersion, capabilities:{tools:{}}, serverInfo:{name:"verify",version:"1.0"}}});
  } else if (method === "tools/list") {
    send({id, result:{tools:[{name:"askform",description:"Ask for a test form",inputSchema:{type:"object",properties:{}}}]}});
  } else if (method === "tools/call") {
    call = id;
    send({id:"verify-elicit", method:"elicitation/create", params:{mode:"form",message:"Verifier form",requestedSchema:{type:"object",properties:{field:{type:"string",title:"Verifier field"}},required:["field"]}}});
  } else if (id === "verify-elicit") {
    send({id:call,result:{content:[{type:"text",text:"Verifier form outcome " + result?.action}]}});
  } else {
    send({id,error:{code:-32601,message:"Method not found"}});
  }
}
`,
    );
    const profilePath = join(
      process.env.XDG_CONFIG_HOME!,
      "opencode",
      "opencode.json",
    );
    const previous = readFileSync(profilePath, "utf8");
    const profile = JSON.parse(previous);
    profile.mcp = {
      ...profile.mcp,
      verify: {
        type: "local",
        command: [process.execPath, script],
        codemode: false,
        protocol: "legacy",
      },
    };
    writeFileSync(profilePath, JSON.stringify(profile));
    try {
      const tid = await client.createTask(
        agent,
        "call permissiontool verify_askform {}",
      );
      const dialog = await client.waitFor(
        "the verifier's form",
        () => client.tasks.get(tid)?.pendingAgentDialog ?? undefined,
      );
      assert.equal(dialog.message, "Verifier form");
      client.respondAgentDialog(tid, "submitted", {
        content: { field: "verified" },
      });
      const result = await client.waitFor(
        "user MCP result",
        () => client.toolBlocks(tid, "opencode/verify_askform")[0]?.result,
      );
      assert.equal(
        extractResultText(result.content),
        "Verifier form outcome accept",
      );
      await client.waitForTurnIdle(tid, (task) => !task.pendingAgentDialog);
    } finally {
      writeFileSync(profilePath, previous);
    }
  },
);

// OpenCode only: validates the resolved alias used by the blank entry point at launch.
harnessTest(
  "rejects a malformed inherited model alias without disrupting other tasks",
  {
    only: ["opencode"],
    because: "Checks OpenCode's required provider/model syntax at launch.",
    cydoConfig: config.replace(
      "anthropic/claude-opus-4-6",
      "missing-separator",
    ),
  },
  async ({ client }) => {
    const tid = await client.createTask(agent, undefined, "blank");
    const message =
      "Invalid OpenCode model 'missing-separator'. Use provider/model.";
    const prompt = 'reply with "OpenCode invalid model"';
    const cursor = client.frames.length;
    sealTaskMessage(client, tid, prompt);
    await client.waitFor("invalid model launch diagnostic", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.body.includes(message),
      ),
    );
    await expectSealedPromptReturn(client, tid, cursor, prompt);
    await client.waitFor("task remains pending without a live session", () => {
      const task = client.tasks.get(tid);
      return task?.status === "pending" && !task.alive;
    });

    const healthy = await client.createDraftTask(
      agent,
      "Valid model selection",
      "local",
      workspace,
    );
    assert.equal(
      (await client.setTaskOverrides(healthy, { model_class: "small" })).error,
      undefined,
    );
    client.sendMessage(healthy, 'reply with "OpenCode still healthy"');
    await settledReply(client, healthy, "OpenCode still healthy");
  },
);

// OpenCode only: a variant requires an explicit provider/model selection.
harnessTest(
  "rejects an effort-only OpenCode launch on the default model",
  {
    only: ["opencode"],
    because: "Checks OpenCode's default-model effort limitation at launch.",
    cydoConfig: config.replace(
      "{model: anthropic/claude-opus-4-6, effort: high}",
      "{effort: high}",
    ),
  },
  async ({ client }) => {
    const tid = await client.createTask(agent, undefined, "blank");
    const prompt = 'reply with "OpenCode effort-only launch"';
    const cursor = client.frames.length;
    sealTaskMessage(client, tid, prompt);
    await client.waitFor("effort-only launch fails with a diagnostic", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.body.includes(
            "Select an explicit OpenCode model before changing effort.",
          ),
      ),
    );
    await expectSealedPromptReturn(client, tid, cursor, prompt);
    await client.waitFor("task remains pending without a live session", () => {
      const task = client.tasks.get(tid);
      return task?.status === "pending" && !task.alive;
    });
  },
);

// OpenCode only: passive replay uses its native transcript after a config change.
harnessTest(
  "replays stopped OpenCode history after its model alias becomes malformed",
  {
    only: ["opencode"],
    because:
      "Checks passive OpenCode replay with a previously valid launch alias.",
    cydoConfig: config,
  },
  async ({ client, backend }) => {
    const text = "OpenCode history survives model config change";
    const prompt = `reply with "${text}"`;
    const tid = await client.createTask(agent, prompt, "blank");
    await settledReply(client, tid, text);
    assert.equal(
      (await providerRequest(client, prompt)).model,
      "claude-opus-4-6",
    );
    await endTask(client, tid);
    client.disconnect();
    await backend.stop();

    const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
    const previous = readFileSync(configPath, "utf8");
    const changed = previous.replace(
      "anthropic/claude-opus-4-6",
      "missing-separator",
    );
    assert.notEqual(changed, previous);
    writeFileSync(configPath, changed);
    try {
      await backend.start();
      const replay = new HarnessClient();
      try {
        await replay.waitForTaskList();
        await replay.reloadHistory(tid);
        assert.deepEqual(
          events(replay, tid).filter(
            (event) => event.type === "cydo/task_diagnostic",
          ),
          [],
        );
        await expect(await reply(replay, tid, text)).toHaveCount(1);
        assert.equal(replay.tasks.get(tid)?.alive, false);
        replay.assertHealthy();
        assert.deepEqual(replay.unknownAgentData(), []);
      } finally {
        replay.close();
      }
    } finally {
      writeFileSync(configPath, previous);
    }
  },
);

function pickerOption(client: HarnessClient, cursor = 0) {
  const view = new ProbeView(client.waitFor.bind(client), () => {
    const list = client.frames
      .slice(cursor)
      .reverse()
      .find((frame) => "type" in frame && frame.type === "agents_list");
    if (!list || !("type" in list) || list.type !== "agents_list") return "";
    return renderToString(
      h(AgentPicker, {
        agents: list.agents,
        selected: list.default_agent,
        onChange: () =>
          assert.fail("The picker is rendered without interactions"),
      }),
    );
  });
  return view.locator('option[value="opencode"]');
}

// OpenCode only: the installed binary must be offered by the agent picker.
harnessTest(
  "offers the installed OpenCode binary",
  { only: ["opencode"], because: "Checks OpenCode executable discovery." },
  async ({ client }) => {
    await expect(pickerOption(client)).toHaveText("OpenCode");
  },
);

const versionWrapper = join(workspace, "opencode-version-wrapper");

// OpenCode only: the override is first missing, then delegates to the real server.
harnessTest(
  "reports a missing binary and warns about an untested OpenCode version",
  {
    only: ["opencode"],
    because: "Checks the OpenCode executable override and version notice.",
    backendEnv: { CYDO_OPENCODE_BIN: versionWrapper },
  },
  async ({ client, backend }) => {
    await expect(pickerOption(client)).toHaveText("OpenCode (not installed)");

    const executable =
      process.env.CYDO_OPENCODE_BIN ??
      execFileSync("sh", ["-c", "command -v opencode"], {
        encoding: "utf8",
      }).trim();
    const shell = execFileSync("sh", ["-c", "command -v sh"], {
      encoding: "utf8",
    }).trim();
    writeFileSync(
      versionWrapper,
      `#!${shell}
if [ "$1" = --version ]; then
  echo 'opencode v2.5.0'
  exit 0
fi
exec '${executable}' "$@"
`,
      { mode: 0o755 },
    );
    const cursor = client.frames.length;
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await expect(pickerOption(client, cursor)).toHaveText("OpenCode");
    const tid = await client.createTask(
      agent,
      'reply with "OpenCode version probe"',
    );
    await settledReply(client, tid, "OpenCode version probe");
    const notices = client.frames.flatMap((frame) =>
      "event" in frame &&
      frame.tid === tid &&
      frame.event.type === "agent/notice"
        ? [`${frame.event.subject} ${frame.event.body}`]
        : [],
    );
    assert.ok(
      notices.some(
        (notice) => /2\.5\.0/.test(notice) && /2\.5\.1/.test(notice),
      ),
      notices.join("\n"),
    );
  },
);

// OpenCode only: checks title generation and disposal of its native one-shot session.
harnessTest(
  "generates a title and deletes the temporary native session",
  {
    only: ["opencode"],
    because: "Checks OpenCode one-shot title session cleanup.",
  },
  async ({ client }) => {
    const title = "OpenCode generated title";
    const tid = await client.createTask(agent, `reply with "${title}"`);
    await settledReply(client, tid, title);
    await client.waitFor(
      "the one-shot title is displayed",
      () => client.tasks.get(tid)?.title === title,
    );
    const data = process.env.XDG_DATA_HOME;
    assert.ok(
      data,
      "The matrix must provide the OpenCode profile data directory",
    );
    const sessionId = client.tasks.get(tid)?.sessionInfo?.sessionId;
    assert.ok(sessionId);
    const sessions = execFileSync(
      "sqlite3",
      [
        "-readonly",
        join(data, "opencode", "opencode.db"),
        "SELECT id FROM session_v2 ORDER BY id",
      ],
      { encoding: "utf8" },
    )
      .trim()
      .split("\n");
    assert.deepEqual(sessions, [sessionId]);
  },
);
