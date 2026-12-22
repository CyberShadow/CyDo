import { admits } from "../../web/src/taskProjections";
import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import type { ItemStartedEvent } from "../../web/src/protocol";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest, sealTaskMessage } from "../lib/harness";

const nativeChildren = {
  only: ["opencode"] as ["opencode"],
  because: "Drives native OpenCode child sessions through their virtual tasks.",
};

const askConfig = `default_agent: opencode
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  opencode:
    driver: opencode
    model_aliases:
      large: {model: anthropic/claude-opus-4-6, effort: high}
      small: {model: anthropic/claude-sonnet-4-6, effort: low}
`;

const relayWrapper = "/tmp/cydo-test-workspace/opencode-child-relay-wrapper";
const relayEnv = { CYDO_OPENCODE_BIN: relayWrapper };

function installRelay(
  directory: string,
  marker: string,
  mode: "child-sse" | "echo",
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
    relayWrapper,
    `#!${bash}
if [[ "$1" == serve && "$OPENCODE_CONFIG_CONTENT" == *instructions* ]]; then
  exec '${process.execPath}' '${relay}' '${executable}' '${directory}' '${marker}' '${mode}' "$@"
fi
exec '${executable}' "$@"
`,
    { mode: 0o700 },
  );
  return () => writeFileSync(join(directory, "admission-release"), "");
}

async function allowPermission(client: HarnessClient, tid: number) {
  const permission = await client.waitFor(
    `permission in task ${tid}`,
    () => client.tasks.get(tid)?.pendingPermission ?? undefined,
  );
  client["send"]({
    type: "permission_prompt_response",
    correlation_id: crypto.randomUUID(),
    tid,
    tool_use_id: permission.toolUseId,
    content: JSON.stringify({ behavior: "allow" }),
  });
}

function childTasks(client: HarnessClient, owner: number) {
  return [...client.tasks.values()].filter(
    (task) =>
      task.parentTid === owner && task.resourceKind === "opencode_session",
  );
}

async function childTask(client: HarnessClient, owner: number) {
  const child = await client.waitForOne("native OpenCode child", () =>
    childTasks(client, owner),
  );
  assert.ok(child.tid);
  assert.equal(child.relationType, "native-subagent");
  return child.tid;
}

function events(client: HarnessClient, tid: number) {
  return client.frames.flatMap((frame) =>
    "event" in frame && frame.tid === tid ? [frame.event] : [],
  );
}

function userRows(client: HarnessClient, tid: number, text: string) {
  return events(client, tid).filter(
    (event): event is ItemStartedEvent =>
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      (event.text === text ||
        event.text ===
          `You are a subagent spawned by another session.\n${text}`),
  );
}

function outcomes(client: HarnessClient, tid: number) {
  return events(client, tid).flatMap((event) =>
    event.type === "turn/result" ? [event.end_reason] : [],
  );
}

async function expectChildReplies(
  client: HarnessClient,
  tid: number,
  ...texts: string[]
) {
  const replies = (await taskView(client, tid)).locator(
    '[data-testid="assistant-text"]',
  );
  await expect(replies).toHaveCount(texts.length);
  for (const [index, text] of texts.entries())
    await expect(replies.nth(index)).toHaveText(text);
}

async function wake(client: HarnessClient, owner: number, count = 1) {
  await expect(
    (await taskView(client, owner)).getByText("parent wake reply", { exact: true }),
  ).toHaveCount(count);
  await client.waitForTurnIdle(owner);
}

const childPrompt = "run command echo hello-child";

// OpenCode only: projects its native spawn, wake and direct child input.
harnessTest(
  "spawns an interactive child and sends a new idle child turn",
  nativeChildren,
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "opencode-spawn-settlement");
    const owner = await client.createTask(
      "opencode",
      `spawn task ${held.prompt}`,
      "blank",
    );
    const child = await childTask(client, owner);
    const wakeResults = () =>
      events(client, owner).filter(
        (event) =>
          event.type === "turn/result" && event.result === "parent wake reply",
      );
    try {
      await held.waitForStart(client);
      await client.waitFor(
        "owner waits for the running child",
        () => client.tasks.get(owner)?.status === "waiting",
      );
      assert.equal(client.tasks.get(child)?.isProcessing, true);
      assert.deepEqual(wakeResults(), []);
      held.release();
      await wake(client, owner);
      await client.waitFor(
        "owner settles after the wake",
        () => client.tasks.get(owner)?.status === "alive",
      );
      assert.equal(wakeResults().length, 1);
    } finally {
      held.release();
    }
    const [row] = userRows(client, child, held.prompt);
    assert.equal(row?.native_origin, "parent_agent");
    assert.deepEqual(userRows(client, owner, held.prompt), []);
    assert.equal(client.toolBlocks(owner, "opencode/shell").length, 0);
    assert.ok(client.toolBlocks(child, "opencode/shell")[0]?.result);
    assert.deepEqual(outcomes(client, child), ["completed"]);
    await expect(
      (await taskView(client, owner)).locator('[data-testid="opencode-child-open"]'),
    ).toHaveAttribute("href", `/task/${child}`);

    const prompt = 'reply with "idle child response"';
    const correlation = sealTaskMessage(client, child, prompt);
    await expect(
      (await taskView(client, child)).getByText("idle child response", { exact: true }),
    ).toBeVisible();
    await wake(client, owner, 2);
    assert.equal(wakeResults().length, 2);
    assert.deepEqual(outcomes(client, child), ["completed", "completed"]);
    const [direct] = userRows(client, child, prompt);
    assert.equal(direct?.correlation_id, correlation);
    assert.equal(direct?.native_origin, undefined);
  },
);

// OpenCode only: the native message store can get ahead of its SSE stream.
harnessTest(
  "reloads child history while the completed native execution is held on SSE",
  { ...nativeChildren, backendEnv: relayEnv },
  async ({ client, backend }) => {
    const earlier = "child reply before the history reload";
    const reply = "child reply held on SSE";
    const release = installRelay(backend.wsDir, reply, "child-sse");
    const history = client["historyRequests"];
    const subscribe = history.subscribe.bind(history);
    history.subscribe = (tid) => {
      if (client.tasks.get(tid)?.resourceKind !== "opencode_session")
        subscribe(tid);
    };
    const owner = await client.createTask(
      "opencode",
      `spawn task reply with "${earlier}"`,
      "blank",
    );
    const child = await childTask(client, owner);
    await wake(client, owner);
    assert.equal(client.tasks.get(child)?.historyLoaded, false);
    const replies = (await taskView(client, child)).locator(
      '[data-testid="assistant-text"]',
    );
    try {
      client.sendMessage(owner, `spawn task again reply with "${reply}"`);
      const completed = join(backend.wsDir, "admission-completed-turns");
      await client.waitFor(
        "relay sees the child succeed while its execution frames are held",
        () => existsSync(completed) && readFileSync(completed, "utf8") === "1",
      );
      history.subscribe = subscribe;
      await client.reloadHistory(child);
      await expect(replies.getByText(earlier, { exact: true })).toHaveCount(1);
      assert.equal(
        await replies.getByText(reply, { exact: true }).count(),
        0,
        "the completed execution's native reply belongs to the held live window",
      );
    } finally {
      release();
    }
    await wake(client, owner, 2);
    await expectChildReplies(client, child, earlier, reply);
    const task = client.tasks.get(child);
    assert.ok(task);
    const executionRows = task.messages
      .filter((row) => row.type === "assistant" || row.type === "result")
      .map((row) => row.type);
    assert.deepEqual(executionRows, [
      "assistant",
      "result",
      "assistant",
      "result",
    ]);
  },
);

// OpenCode only: uses native steering inside an existing child execution.
for (const sender of ["user", "parent"] as const) {
  harnessTest(
    `consumes a ${sender} steer in the running child`,
    sender === "user"
      ? { ...nativeChildren, cydoConfig: askConfig, backendEnv: relayEnv }
      : nativeChildren,
    async ({ client, backend }) => {
      const held = blockedCommand(backend.wsDir, `opencode-child-${sender}`);
      const reply = "child steer delivered";
      const releaseEcho =
        sender === "user"
          ? installRelay(backend.wsDir, reply, "echo")
          : undefined;
      const owner = await client.createTask(
        "opencode",
        `spawn task ${held.prompt}`,
        "blank",
      );
      try {
        if (sender === "user") await allowPermission(client, owner);
        const child = await childTask(client, owner);
        if (sender === "user") await allowPermission(client, child);
        await held.waitForStart(client);
        const prompt = `reply with "${reply}"`;
        const pending = (await taskView(client, child))
          .locator(".user-message.pending")
          .filter({ hasText: prompt });
        const correlation =
          sender === "user"
            ? sealTaskMessage(client, child, prompt)
            : client.sendMessage(owner, `spawn task again ${prompt}`);
        if (releaseEcho) {
          await expect(pending).toHaveCount(1);
          assert.deepEqual(userRows(client, child, prompt), []);
          releaseEcho();
        }
        const echo = await client.waitForOne("steer echoed in child", () =>
          userRows(client, child, prompt),
        );
        assert.ok(echo.uuid);
        if (sender === "user") {
          assert.equal(echo.correlation_id, correlation);
          await expect(
            (await taskView(client, child))
              .locator(".user-message")
              .filter({ hasText: prompt }),
          ).toHaveCount(1);
        } else assert.equal(echo.native_origin, "parent_agent");

        const consumption = () =>
          events(client, child).flatMap((event) =>
            event.type === "user_message/consumed" && event.uuid === echo.uuid
              ? [event.consumed_as]
              : [],
          );
        assert.deepEqual(consumption(), []);
        assert.deepEqual(outcomes(client, child), []);
        held.release();
        await wake(client, owner);
        await expect(
          (await taskView(client, child)).getByText("child steer delivered", {
            exact: true,
          }),
        ).toBeVisible();
        type ProviderRequest = {
          messages: {
            role: string;
            content: string | { type: string; text?: string }[];
          }[];
        };
        const followedToolResult = readMockCapture<ProviderRequest>(
          "anthropic",
        ).some(({ messages }) => {
          const blocks = messages.flatMap(({ role, content }) =>
            role === "user"
              ? typeof content === "string"
                ? [{ type: "text", text: content }]
                : content
              : [],
          );
          const toolResult = blocks.findIndex(
            (block) => block.type === "tool_result",
          );
          return (
            toolResult >= 0 &&
            blocks
              .slice(toolResult + 1)
              .some((block) => block.type === "text" && block.text === prompt)
          );
        });
        assert.ok(
          followedToolResult,
          "the native provider receives the steer after the tool result",
        );
        assert.deepEqual(consumption(), ["steering"]);
        assert.deepEqual(outcomes(client, child), ["completed"]);
        assert.equal(childTasks(client, owner).length, 1);
      } finally {
        releaseEcho?.();
        held.release();
      }
    },
  );
}

// OpenCode only: a native child permission must be answered on its own route.
for (const behavior of ["allow", "deny"] as const) {
  harnessTest(
    `applies a child shell permission ${behavior}`,
    { ...nativeChildren, cydoConfig: askConfig },
    async ({ client, backend }) => {
      const marker = join(backend.wsDir, "child-permission-marker");
      const owner = await client.createTask(
        "opencode",
        `spawn task run command touch '${marker}'`,
        "blank",
      );
      const launch = await client.waitFor(
        "permission to spawn the child in the owner",
        () => client.tasks.get(owner)?.pendingPermission ?? undefined,
      );
      assert.equal(launch.toolName, "subagent");
      client["send"]({
        type: "permission_prompt_response",
        correlation_id: crypto.randomUUID(),
        tid: owner,
        tool_use_id: launch.toolUseId,
        content: JSON.stringify({ behavior: "allow" }),
      });
      const child = await childTask(client, owner);
      const permission = await client.waitFor(
        "permission in child",
        () => client.tasks.get(child)?.pendingPermission ?? undefined,
      );
      assert.ok(!client.tasks.get(owner)?.pendingPermission);
      assert.ok(!existsSync(marker));
      client["send"]({
        type: "permission_prompt_response",
        correlation_id: crypto.randomUUID(),
        tid: child,
        tool_use_id: permission.toolUseId,
        content: JSON.stringify({ behavior }),
      });
      await wake(client, owner);
      const result = client.toolBlocks(child, "opencode/shell")[0]?.result;
      assert.ok(result);
      assert.equal(result.isError ?? false, behavior === "deny");
      assert.equal(existsSync(marker), behavior === "allow");
    },
  );
}

// OpenCode only: Interrupt on the virtual task targets the native child session.
harnessTest(
  "interrupts a running child and wakes the owner",
  nativeChildren,
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "opencode-child-interrupt");
    const owner = await client.createTask(
      "opencode",
      `spawn task ${held.prompt}`,
      "blank",
    );
    try {
      const child = await childTask(client, owner);
      await held.waitForStart(client);
      client.interrupt(child);
      await wake(client, owner);
      assert.deepEqual(outcomes(client, child), ["interrupted"]);
      await expect(
        (await taskView(client, child)).locator('.result-divider[title="Interrupted"]'),
      ).toHaveCount(1);
      const result = client.tasks
        .get(child)
        ?.messages.find((row) => row.type === "result");
      assert.equal(result?.resultData?.stopReason, "user");
      const wakeRow = client.tasks
        .get(owner)
        ?.messages.find(
          (row) => row.type === "user" && row.nativeOrigin === "subagent",
        );
      assert.ok(wakeRow, "owner receives the native subagent wake row");
      assert.match(
        canonicalUserTextFromDisplayMessage(wakeRow),
        /\bSubagent cancelled\b/,
      );
    } finally {
      held.release();
    }
  },
);

// OpenCode only: owner Interrupt and End must leave the native child running.
for (const action of ["interrupt", "end"] as const) {
  harnessTest(
    `owner ${action} leaves its running child intact`,
    nativeChildren,
    async ({ client, backend }) => {
      const held = blockedCommand(backend.wsDir, `opencode-owner-${action}`);
      const owner = await client.createTask(
        "opencode",
        `spawn task ${held.prompt}`,
        "blank",
      );
      try {
        const child = await childTask(client, owner);
        await held.waitForStart(client);
        await client.waitForTurnIdle(owner);
        if (action === "interrupt") {
          client.sendMessage(owner, "stall session before response headers");
          await client.waitFor(
            "owner has a turn to interrupt",
            () => client.tasks.get(owner)?.turnWorking,
          );
          client.interrupt(owner);
          await client.waitFor("owner turn interrupted", () =>
            outcomes(client, owner).includes("interrupted"),
          );
        } else {
          client.closeStdin(owner);
          await client.waitFor(
            "owner registers End",
            () => client.tasks.get(owner)?.endRequested,
          );
        }
        assert.equal(client.tasks.get(owner)?.alive, true);
        assert.equal(client.tasks.get(child)?.isProcessing, true);
        assert.deepEqual(outcomes(client, child), []);
        held.release();
        await wake(client, owner);
        assert.deepEqual(outcomes(client, child), ["completed"]);
        if (action === "end") {
          await client.waitFor(
            "owner lease closes",
            () => client.tasks.get(owner)?.alive === false,
          );
          assert.equal(
            typeof client.tasks.get(child)?.actionRefusals?.send,
            "string",
          );
          assert.equal(
            typeof client.tasks.get(child)?.actionRefusals?.draft,
            "string",
          );
          await client.reloadHistory(child);
          assert.equal(client.tasks.get(child)?.status, "completed");
          assert.ok(client.toolBlocks(child, "opencode/shell")[0]?.result);
          await expect(
            (await taskView(client, child)).getByText(held.prompt),
          ).toHaveCount(1);
        }
      } finally {
        held.release();
      }
    },
  );
}

// OpenCode only: a native child shell can outlive the child's first turn.
harnessTest(
  "owner End waits for a native child background shell",
  nativeChildren,
  async ({ client, backend }) => {
    const gate = blockedCommand(backend.wsDir, "opencode-child-background");
    const finished = `${gate.started}.finished`;
    const command = `touch '${gate.started}' && until test -f '${gate.releasePath}'; do sleep 0.1; done; touch '${finished}' && echo bg-done`;
    const owner = await client.createTask(
      "opencode",
      `spawn task run background command ${command}`,
      "blank",
    );
    try {
      const child = await childTask(client, owner);
      await gate.waitForStart(client);
      await wake(client, owner);
      assert.deepEqual(outcomes(client, child), ["completed"]);
      assert.equal(existsSync(finished), false);

      client.closeStdin(owner);
      await client.waitFor(
        "owner registers End",
        () => client.tasks.get(owner)?.endRequested,
      );
      assert.equal(client.tasks.get(owner)?.alive, true);
      assert.equal(client.tasks.get(owner)?.ending, false);

      gate.release();
      await client.waitFor("owner ends after the child shell exits", () => {
        if (client.tasks.get(owner)?.alive !== false) return false;
        assert.ok(
          existsSync(finished),
          "the child shell survived End and ran to completion",
        );
        return true;
      });
    } finally {
      gate.release();
    }
  },
);

// OpenCode only: child sessions persist and rediscover from the owner's history.
harnessTest(
  "rediscovers the same child and replays its history once after restart",
  nativeChildren,
  async ({ client, backend }) => {
    const owner = await client.createTask(
      "opencode",
      `spawn task ${childPrompt}`,
      "blank",
    );
    const child = await childTask(client, owner);
    await wake(client, owner);
    const livePermissionMode =
      client.tasks.get(owner)?.sessionInfo?.permission_mode;
    assert.equal(livePermissionMode, "default");
    const resourceId = client.tasks.get(child)?.resourceId;
    assert.ok(resourceId);
    client.disconnect();
    await backend.stop();
    const db = join(backend.workDir, "data/cydo/cydo.db");
    const sql = (statement: string) =>
      execFileSync("sqlite3", [db, statement], { encoding: "utf8" }).trim();
    sql(`DELETE FROM tasks WHERE tid = ${child};`);
    assert.equal(sql(`SELECT tid FROM tasks WHERE tid = ${child};`), "");
    await backend.start();
    await client.reconnect();
    client.subscribeHistory(owner);
    await client.waitForHistory();
    assert.equal(
      client.tasks.get(owner)?.sessionInfo?.permission_mode,
      livePermissionMode,
    );
    const rediscovered = await childTask(client, owner);
    assert.equal(client.tasks.get(rediscovered)?.resourceId, resourceId);
    assert.equal(
      sql(
        `SELECT resource_kind || ':' || resource_id FROM tasks WHERE tid = ${rediscovered} AND parent_tid = ${owner};`,
      ),
      `opencode_session:${resourceId}`,
    );
    client.subscribeHistory(rediscovered);
    await client.waitForHistory();
    const replay = client.tasks.get(rediscovered);
    assert.ok(replay?.historyLoaded);
    const prompts = replay.messages.filter(
      (message) =>
        message.type === "user" &&
        canonicalUserTextFromDisplayMessage(message).endsWith(childPrompt),
    );
    assert.deepEqual(
      prompts.map((message) => message.nativeOrigin),
      ["parent_agent"],
    );
    assert.equal(client.toolBlocks(rediscovered, "opencode/shell").length, 1);
  },
);

// OpenCode only: reopens native history while preserving the persisted virtual row.
harnessTest(
  "restarts with the same child task and one copy of its transcript",
  nativeChildren,
  async ({ client, backend }) => {
    const reply = "child transcript survives restart";
    const prompt = `reply with "${reply}"`;
    const owner = await client.createTask(
      "opencode",
      `spawn task ${prompt}`,
      "blank",
    );
    const tid = await childTask(client, owner);
    const resourceId = client.tasks.get(tid)?.resourceId;
    assert.ok(resourceId);
    await wake(client, owner);
    client.closeStdin(owner);
    await client.waitFor(
      "owner lease closes",
      () => client.tasks.get(owner)?.alive === false,
    );
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await client.reloadHistory(owner);
    assert.equal(await childTask(client, owner), tid);
    assert.equal(client.tasks.get(tid)?.resourceId, resourceId);
    const replay = await client.reloadHistory(tid);
    assert.equal(
      replay.messages.filter(
        (message) =>
          message.type === "user" &&
          canonicalUserTextFromDisplayMessage(message).endsWith(prompt),
      ).length,
      1,
    );
    await expect(
      (await taskView(client, tid))
        .locator('[data-testid="assistant-text"]')
        .getByText(reply, { exact: true }),
    ).toHaveCount(1);
    assert.equal(
      (await client.setTaskOverrides(owner, { allow_native_subagents: false }))
        .error,
      undefined,
    );
    client.resumeTask(owner);
    await client.waitFor(
      "rediscovered child accepts direct input",
      () => admits(client.tasks.get(tid), "send"),
    );
    const followUp = "child reply after restart";
    const followUpPrompt = `reply with "${followUp}"`;
    sealTaskMessage(client, tid, followUpPrompt);
    await expect(
      (await taskView(client, tid)).getByText(followUp, { exact: true }),
    ).toHaveCount(1);
    await client.waitFor("restarted child finishes the follow-up", () =>
      events(client, tid).some(
        (event) =>
          event.type === "turn/result" &&
          event.end_reason === "completed" &&
          event.result === followUp,
      ),
    );
    const nativeData = process.env.XDG_DATA_HOME;
    assert.ok(nativeData);
    assert.match(resourceId, /^ses_[a-zA-Z0-9]+$/);
    const nativeTypes = execFileSync(
      "sqlite3",
      [
        join(nativeData, "opencode", "opencode.db"),
        `SELECT type FROM session_message WHERE session_id = '${resourceId}' ORDER BY seq;`,
      ],
      { encoding: "utf8" },
    )
      .trim()
      .split("\n");
    const task = client.tasks.get(tid);
    assert.ok(task);
    assert.deepEqual(
      task.messages
        .filter((row) => row.type === "user")
        .map((row) =>
          canonicalUserTextFromDisplayMessage(row).split("\n").at(-1),
        ),
      [prompt, followUpPrompt],
    );
    await expectChildReplies(client, tid, reply, followUp);
    assert.equal(
      task.messages.filter(
        (row) =>
          row.type === "result" && row.resultData?.endReason === "completed",
      ).length,
      nativeTypes.filter((type) => type === "idle").length,
    );
    assert.equal(nativeTypes.filter((type) => type === "idle").length, 2);

    await client.waitForTurnIdle(owner);
    client.sendMessage(owner, `spawn task ${childPrompt}`);
    await expect(
      (await taskView(client, owner)).getByText("Subagents are unavailable.", {
        exact: true,
      }),
    ).toBeVisible();
    await client.waitForTurnIdle(owner);
    assert.deepEqual(
      childTasks(client, owner).map((child) => child.tid),
      [tid],
    );
  },
);

// OpenCode only: checks the native provider tool list on an ordinary task.
harnessTest(
  "does not spawn a native child when subagents are denied",
  nativeChildren,
  async ({ client }) => {
    const owner = await client.createTask(
      "opencode",
      `spawn task ${childPrompt}`,
    );
    await expect(
      (await taskView(client, owner)).getByText("Subagents are unavailable.", {
        exact: true,
      }),
    ).toBeVisible();
    await client.waitForTurnIdle(owner);
    assert.deepEqual(childTasks(client, owner), []);
  },
);

// OpenCode only: checks the resumed native inbox under a real process crash.
harnessTest(
  "delivers a persisted child steer after owner restart",
  nativeChildren,
  async ({ client, backend }) => {
    const held = blockedCommand(backend.wsDir, "parked-child-steer");
    const owner = await client.createTask(
      "opencode",
      `spawn task ${held.prompt}`,
      "blank",
    );
    const child = await childTask(client, owner);
    const childId = client.tasks.get(child)?.resourceId;
    assert.match(childId ?? "", /^ses_\w+$/);
    const nativeData = process.env.XDG_DATA_HOME;
    assert.ok(nativeData);
    const db = join(nativeData, "opencode", "opencode.db");
    const parked = 'reply with "parked child message"';
    try {
      await held.waitForStart(client);
      await client.waitForTurnIdle(owner);
      const nonce = sealTaskMessage(client, child, parked);
      const echo = await client.waitForOne("parked native echo", () =>
        userRows(client, child, parked),
      );
      assert.equal(echo.correlation_id, nonce);
      assert.match(echo.uuid ?? "", /^msg_[0-9a-f-]+$/);
      client.disconnect();
      await backend.crash();
      const pending = execFileSync(
        "sqlite3",
        [
          db,
          `SELECT id FROM session_inbox WHERE session_id = '${childId}' AND id = '${echo.uuid}';`,
        ],
        { encoding: "utf8" },
      ).trim();
      assert.equal(pending, echo.uuid);
      const latest = execFileSync(
        "sqlite3",
        [
          db,
          `SELECT type FROM session_message WHERE session_id = '${childId}' ORDER BY seq DESC LIMIT 1;`,
        ],
        { encoding: "utf8" },
      ).trim();
      assert.equal(latest, "assistant");

      await backend.start();
      await client.reconnect();
      client.sendMessage(owner, 'reply with "restarted owner"');
      await expect(
        (await taskView(client, owner)).getByText("restarted owner", { exact: true }),
      ).toBeVisible();
      await client.waitFor(
        "resumed child route",
        () => admits(client.tasks.get(child), "send"),
      );
      client.subscribeHistory(child);
      await client.waitForHistory();
      const offset = client.frames.length;
      sealTaskMessage(client, child, 'reply with "restarted child"');
      const consumed = await client.waitFor(
        "delivery of parked child steer",
        () =>
          client.frames
            .slice(offset)
            .flatMap((frame) =>
              "event" in frame &&
              frame.tid === child &&
              frame.event.type === "user_message/consumed" &&
              frame.event.uuid === echo.uuid
                ? [frame.event]
                : [],
            )[0],
      );
      assert.equal(consumed.correlation_id, nonce);
      const liveEcho = client.frames
        .slice(offset)
        .flatMap((frame) =>
          "event" in frame &&
          frame.tid === child &&
          frame.event.type === "item/started" &&
          frame.event.uuid === echo.uuid
            ? [frame.event]
            : [],
        )[0];
      assert.ok(liveEcho);
      assert.equal(
        liveEcho.history_boundary,
        undefined,
        "Live snapshot echo after an interrupted execution gained a boundary",
      );
      await expect(
        (await taskView(client, child)).getByText("restarted child", { exact: true }),
      ).toBeVisible();
      await client.waitForTurnIdle(child);
      client.closeStdin(owner);
      await client.waitFor(
        "owner lease closes before replay",
        () => !client.tasks.get(owner)?.alive,
      );
      client.disconnect();
      await backend.restart();
      await client.reconnect();
      await client.reloadHistory(owner);
      await client.reloadHistory(child);
      const restored = userRows(client, child, parked).filter(
        (row) => row.is_replay && row.uuid === echo.uuid,
      );
      assert.ok(restored.length);
      assert.ok(restored.every((row) => row.history_boundary === undefined));
    } finally {
      held.release();
    }
  },
);
