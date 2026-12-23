import assert from "node:assert/strict";
import { copyFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import { HarnessClient } from "../../web/src/headless/client";
import { extractResultText } from "../../web/src/toolResultFields";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";

const workspace = "/tmp/cydo-test-workspace";
const replyLog = join(workspace, "elicitation-replies.jsonl");
const trigger = join(workspace, "elicitation-trigger.json");
const signal = join(workspace, "elicitation-signal");

const claude = {
  only: ["claude"] as ["claude"],
  because: "Only Claude's driver handles MCP elicitation requests so far",
};

function config(permissions: string) {
  return `default_agent: claude
workspaces:
  local:
    root: ${workspace}
    permissions: {${permissions}}
agents:
  claude: {driver: claude}
`;
}

function installServer(env: Record<string, string> = {}) {
  const script = join(workspace, "elicitation-mcp-fixture.mjs");
  copyFileSync("elicitation-mcp-fixture.mjs", script);
  writeFileSync(
    join(workspace, ".mcp.json"),
    JSON.stringify({
      mcpServers: {
        fx: {
          command: process.execPath,
          args: [script],
          env: { FIXTURE_LOG: replyLog, ...env },
        },
      },
    }),
  );
  writeFileSync(
    join(workspace, ".claude/settings.local.json"),
    JSON.stringify({ enableAllProjectMcpServers: true }),
  );
}

/** What the server received, per elicitation it made. */
function replies(): { message: string; reply: unknown }[] {
  if (!existsSync(replyLog)) return [];
  return readFileSync(replyLog, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as { message: string; reply: unknown });
}

function waitForReplies(client: HarnessClient, count: number) {
  return client.waitFor(`${count} replies at the server`, () => {
    const received = replies();
    return received.length >= count ? received : undefined;
  });
}

function callElicit(params: unknown, options: Record<string, string> = {}) {
  return `call permissiontool mcp__fx__elicit ${JSON.stringify({ params, ...options })}`;
}

function simpleForm(message: string) {
  return {
    mode: "form",
    message,
    requestedSchema: {
      type: "object",
      properties: { answer: { type: "string" } },
    },
  };
}

function urlRequest(url: string, elicitationId: string) {
  return { mode: "url", message: "Sign in", url, elicitationId };
}

function pendingDialog(client: HarnessClient, tid: number, previous?: string) {
  return client.waitFor("a pending agent dialog", () => {
    const dialog = client.tasks.get(tid)?.pendingAgentDialog;
    return dialog && dialog.dialog_id !== previous ? dialog : undefined;
  });
}

/** The text results of the fixture's tool calls, in call order. */
function toolResults(client: HarnessClient, tid: number): string[] {
  return [...(client.tasks.get(tid)?.blocks.values() ?? [])].flatMap(
    (block) => {
      if (block.toolServer !== "fx" || !block.result) return [];
      const text = extractResultText(block.result.content);
      return text === null ? [] : [text];
    },
  );
}

/** Wait until the dialog is gone and the turn ended after `results` calls. */
function settled(client: HarnessClient, tid: number, results = 1) {
  return client.waitForTurnIdle(tid, (task) => {
    const last = task.messages.at(-1);
    return (
      !task.pendingAgentDialog &&
      toolResults(client, tid).length >= results &&
      last?.type === "result"
    );
  });
}

/** Each conversation row's kind: what an elicitation must not add to. */
function rows(client: HarnessClient, tid: number): string[] {
  return client.tasks.get(tid)!.messages.map((message) => message.type);
}

/** A task's first turn: one tool call and the reply to its result. */
const oneCall = ["system", "user", "assistant", "assistant", "result"];

async function assertNativeSource(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
  dialogId: string,
) {
  const dialog = client.tasks.get(tid)?.pendingAgentDialog;
  assert.equal(dialog?.dialog_id, dialogId);
  const seq = dialog.source_seq;
  assert.ok(typeof seq === "number", "the open form has no source");
  const raw = JSON.stringify(await rawSource(backend, tid, seq));
  for (const part of ["control_request", "elicitation", dialogId])
    assert.ok(raw.includes(part), `raw source lacks ${part}: ${raw}`);
}

// Claude-only: the exact request from the bug report, from Claude's CLI.
harnessTest(
  "shows the google-sheets approval form and returns the chosen option",
  {
    ...claude,
    claudeProtocol: { expect: ["control_request/elicitation"] },
  },
  async ({ client, agentType, backend }) => {
    installServer();
    const message =
      'You are about to update values in the spreadsheet **"house-todo"**.\n\n**Range:** `Задачи!B181:F182`';
    const tid = await client.createTask(
      agentType,
      callElicit({
        mode: "form",
        message,
        requestedSchema: {
          type: "object",
          properties: {
            approval_choice: {
              type: "string",
              title: "Allow this app to use update_values for this file?",
              enum: [
                "ALLOW_ONCE",
                "ALLOW_RESOURCE_ALWAYS",
                "ALLOW_TOOL_ALWAYS",
                "DENY_ONCE",
              ],
              enumNames: [
                "Allow once",
                "Always allow for this file",
                "Always allow this tool",
                "Don't allow",
              ],
            },
          },
          required: ["approval_choice"],
        },
      }),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.kind, "form");
    assert.equal(dialog.server, "fx");
    assert.equal(dialog.message, message);
    assert.equal(dialog.can_decline, true);
    assert.deepEqual(dialog.fields, [
      {
        key: "approval_choice",
        type: "choice",
        label: "Allow this app to use update_values for this file?",
        required: true,
        options: [
          { value: "ALLOW_ONCE", label: "Allow once" },
          {
            value: "ALLOW_RESOURCE_ALWAYS",
            label: "Always allow for this file",
          },
          { value: "ALLOW_TOOL_ALWAYS", label: "Always allow this tool" },
          { value: "DENY_ONCE", label: "Don't allow" },
        ],
      },
    ]);
    assert.ok(client.tasks.get(tid)!.needsAttention);
    await assertNativeSource(client, backend, tid, dialog.dialog_id);
    const openRows = rows(client, tid);
    assert.deepEqual(openRows, ["system", "user", "assistant"]);

    client.respondAgentDialog(tid, "submitted", {
      content: { approval_choice: "ALLOW_ONCE" },
    });
    await settled(client, tid);
    assert.deepEqual(replies(), [
      {
        message,
        reply: {
          action: "accept",
          content: { approval_choice: "ALLOW_ONCE" },
        },
      },
    ]);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

// Claude-only: Claude rewrites the requested schema before forwarding it.
harnessTest(
  "forwards every form field type and returns the content unchanged",
  claude,
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit({
        mode: "form",
        message: "All fields",
        requestedSchema: {
          type: "object",
          title: "All fields",
          properties: {
            "1": { type: "string" },
            zstr: {
              type: "string",
              title: "Str",
              description: "A string",
              minLength: 2,
              maxLength: 10,
              default: "abc",
              pattern: "^[a-z]+$",
            },
            email: { type: "string", format: "email" },
            uri: { type: "string", format: "uri" },
            date: { type: "string", format: "date" },
            dt: { type: "string", format: "date-time" },
            num: { type: "number", minimum: 0.5, maximum: 9.5, default: 1.5 },
            int: { type: "integer", minimum: 1, maximum: 5, default: 3 },
            bool: { type: "boolean", default: true },
            enum1: { type: "string", enum: ["r", "g"], default: "g" },
            enumNames: {
              type: "string",
              enum: ["r", "g"],
              enumNames: ["Red", "Green"],
            },
            oneOf: {
              type: "string",
              oneOf: [
                { const: "r", title: "Red" },
                { const: "g", title: "Green" },
              ],
              default: "r",
            },
            multi: {
              type: "array",
              minItems: 1,
              maxItems: 2,
              items: { type: "string", enum: ["a", "b", "c"] },
              default: ["a"],
            },
            multiT: {
              type: "array",
              title: "Multi titled",
              minItems: 1,
              maxItems: 2,
              items: {
                anyOf: [
                  { const: "a", title: "Aye" },
                  { const: "b", title: "Bee" },
                ],
              },
              default: ["b"],
            },
            afirst: { type: "string" },
          },
          required: ["zstr", "int"],
        },
      }),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    const redGreen = [
      { value: "r", label: "Red" },
      { value: "g", label: "Green" },
    ];
    assert.deepEqual(dialog.fields, [
      { key: "1", type: "text", label: "1" },
      {
        key: "zstr",
        type: "text",
        label: "Str",
        description: "A string",
        required: true,
        min_length: 2,
        max_length: 10,
        default: "abc",
      },
      { key: "email", type: "text", label: "email", format: "email" },
      { key: "uri", type: "text", label: "uri", format: "uri" },
      { key: "date", type: "text", label: "date", format: "date" },
      { key: "dt", type: "text", label: "dt", format: "date-time" },
      {
        key: "num",
        type: "number",
        label: "num",
        minimum: 0.5,
        maximum: 9.5,
        default: 1.5,
      },
      {
        key: "int",
        type: "integer",
        label: "int",
        required: true,
        minimum: 1,
        maximum: 5,
        default: 3,
      },
      { key: "bool", type: "boolean", label: "bool", default: true },
      {
        key: "enum1",
        type: "choice",
        label: "enum1",
        options: [
          { value: "r", label: "r" },
          { value: "g", label: "g" },
        ],
        default: "g",
      },
      {
        key: "enumNames",
        type: "choice",
        label: "enumNames",
        options: redGreen,
      },
      {
        key: "oneOf",
        type: "choice",
        label: "oneOf",
        options: redGreen,
        default: "r",
      },
      {
        key: "multi",
        type: "choices",
        label: "multi",
        options: [
          { value: "a", label: "a" },
          { value: "b", label: "b" },
          { value: "c", label: "c" },
        ],
        min_items: 1,
        max_items: 2,
        default: ["a"],
      },
      {
        key: "multiT",
        type: "choices",
        label: "Multi titled",
        options: [
          { value: "a", label: "Aye" },
          { value: "b", label: "Bee" },
        ],
        min_items: 1,
        max_items: 2,
        default: ["b"],
      },
      { key: "afirst", type: "text", label: "afirst" },
    ]);

    const content = {
      "1": "один",
      zstr: "hello",
      email: "a@example.com",
      uri: "https://example.com/x?y=1",
      date: "2026-01-02",
      dt: "2026-01-02T03:04:05.000Z",
      num: 2.25,
      int: 2,
      bool: false,
      enum1: "r",
      enumNames: "g",
      oneOf: "g",
      multi: ["a", "c"],
      multiT: ["a"],
      afirst: 'quote " and\nnewline',
    };
    client.respondAgentDialog(tid, "submitted", { content });
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "accept", content });
  },
);

// Claude-only: an answer travels back through Claude's control protocol.
harnessTest(
  "returns decline and dismiss to the server",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("decline me")),
      "blank",
    );
    const first = await pendingDialog(client, tid);
    client.respondAgentDialog(tid, "declined");
    await settled(client, tid);
    assert.deepEqual(rows(client, tid), oneCall);

    client.sendMessage(tid, callElicit(simpleForm("dismiss me")));
    await pendingDialog(client, tid, first.dialog_id);
    client.respondAgentDialog(tid, "cancelled");
    await settled(client, tid, 2);
    assert.deepEqual(replies(), [
      { message: "decline me", reply: { action: "decline" } },
      { message: "dismiss me", reply: { action: "cancel" } },
    ]);
    assert.deepEqual(rows(client, tid), [...oneCall, ...oneCall]);
  },
);

for (const policy of ["allow", "deny"]) {
  // Claude-only: the CLI forwards requests made outside any tool call.
  harnessTest(
    `shows a form under permission policy ${policy}`,
    { ...claude, cydoConfig: config(`policy: ${policy}`) },
    async ({ client, agentType }) => {
      installServer({ ELICIT_TRIGGER: trigger });
      const tid = await client.createTask(
        agentType,
        'reply with "ready"',
        "blank",
      );
      await client.waitForTurnIdle(tid, (task) =>
        task.messages.some((message) => message.type === "result"),
      );
      const before = rows(client, tid);
      writeFileSync(trigger, JSON.stringify(simpleForm("while idle")));
      const dialog = await pendingDialog(client, tid);
      assert.equal(dialog.kind, "form");
      assert.equal(client.tasks.get(tid)!.pendingPermission, null);
      client.respondAgentDialog(tid, "submitted", {
        content: { answer: "yes" },
      });
      assert.deepEqual((await waitForReplies(client, 1))[0]!.reply, {
        action: "accept",
        content: { answer: "yes" },
      });
      await client.waitFor(
        "the form to close",
        () => !client.tasks.get(tid)!.pendingAgentDialog,
      );
      assert.deepEqual(rows(client, tid), before);
    },
  );
}

// Claude-only: the CLI is told that an expired form was cancelled.
harnessTest(
  "cancels a form after prompt_timeout",
  { ...claude, cydoConfig: config("prompt_timeout: 1") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("expires")),
      "blank",
    );
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "expires", reply: { action: "cancel" } },
    ]);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

// Claude-only: a live CLI request stays open past CyDo's deadline.
harnessTest(
  "keeps a form open once its countdown is stopped",
  { ...claude, cydoConfig: config("prompt_timeout: 10") },
  async ({ client, agentType }) => {
    installServer();
    const before = Date.now();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("take your time")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    const deadline = dialog.deadline_ms!;
    assert.ok(deadline >= before + 10_000, `deadline ${deadline}`);
    assert.ok(deadline <= Date.now() + 10_000, `deadline ${deadline}`);
    client.cancelAgentDialogTimeout(tid);
    await client.waitFor("the countdown to stop", () => {
      const head = client.tasks.get(tid)!.pendingAgentDialog;
      return head?.dialog_id === dialog.dialog_id && !head.deadline_ms;
    });
    await delay(deadline + 1500 - Date.now());
    assert.equal(
      client.tasks.get(tid)!.pendingAgentDialog?.dialog_id,
      dialog.dialog_id,
    );
    assert.deepEqual(replies(), []);
    client.respondAgentDialog(tid, "submitted", { content: {} });
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "accept", content: {} });
  },
);

// Claude-only: a live CLI request with no CyDo deadline.
harnessTest(
  "sends no deadline with prompt_timeout 0",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("forever")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.deadline_ms, undefined);
    client.respondAgentDialog(tid, "cancelled");
    await settled(client, tid);
  },
);

// Claude-only: the CLI runs read-only MCP tools in parallel.
harnessTest(
  "queues two open forms and starts each countdown when shown",
  { ...claude, cydoConfig: config("prompt_timeout: 60") },
  async ({ client, agentType }) => {
    installServer({ READONLY: "1" });
    const tid = await client.createTask(
      agentType,
      `call permissiontools mcp__fx__elicit ${JSON.stringify([
        { params: simpleForm("first") },
        { params: simpleForm("second") },
      ])}`,
      "blank",
    );
    const head = await pendingDialog(client, tid);
    await client.waitFor(
      "both requests to be open",
      () =>
        client.frames.filter(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "agent/dialog_source" &&
            frame.event.open,
        ).length === 2,
    );
    assert.equal(
      client.tasks.get(tid)!.pendingAgentDialog!.dialog_id,
      head.dialog_id,
    );
    // Separate the second form's arrival from the moment it is shown.
    await delay(1500);
    const answeredAt = Date.now();
    client.respondAgentDialog(tid, "submitted", {
      content: { answer: `for ${head.message}` },
    });
    const next = await pendingDialog(client, tid, head.dialog_id);
    assert.deepEqual(
      new Set([head.message, next.message]),
      new Set(["first", "second"]),
    );
    assert.ok(
      next.deadline_ms! >= answeredAt + 60_000,
      `the hidden form's countdown ran: ${next.deadline_ms! - answeredAt}`,
    );
    client.respondAgentDialog(tid, "submitted", {
      content: { answer: `for ${next.message}` },
    });
    await settled(client, tid, 2);
    assert.deepEqual(
      replies(),
      [head, next].map((dialog) => ({
        message: dialog.message,
        reply: {
          action: "accept",
          content: { answer: `for ${dialog.message}` },
        },
      })),
    );
  },
);

// Claude-only: the CLI reports the server's withdrawal as a cancel frame.
harnessTest(
  "removes a form the server withdraws",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("withdrawn"), { cancelWhen: signal }),
      "blank",
    );
    await pendingDialog(client, tid);
    writeFileSync(signal, "");
    await settled(client, tid);
    assert.deepEqual(toolResults(client, tid), ['"withdrawn"']);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

// Claude-only: interrupting makes the CLI withdraw its request.
harnessTest(
  "removes a form on interrupt",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("interrupted")),
      "blank",
    );
    await pendingDialog(client, tid);
    client.interrupt(tid);
    await client.waitForTurnIdle(
      tid,
      (task) =>
        !task.pendingAgentDialog &&
        task.messages.some((message) => message.type === "result"),
    );
    assert.deepEqual((await waitForReplies(client, 1))[0]!.reply, {
      action: "cancel",
    });
    assert.equal(client.tasks.get(tid)!.alive, true);
  },
);

// Claude-only: End must answer before closing the CLI's stdin.
harnessTest(
  "cancels a form on End and lets the turn finish",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("ending")),
      "blank",
    );
    await pendingDialog(client, tid);
    await client.waitForHistory();
    const beforeEnd = client.frames.length;
    client.closeStdin(tid);
    // The process exit reloads the history from Claude's transcript; the rows
    // are final only once that replay is over.
    await client.waitFor("the history replay after End", () => {
      const frames = client.frames.slice(beforeEnd);
      const reload = frames.findIndex(
        (frame) =>
          "type" in frame && frame.type === "task_reload" && frame.tid === tid,
      );
      return (
        reload !== -1 &&
        frames
          .slice(reload + 1)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_history_end" &&
              frame.tid === tid,
          )
      );
    });
    await client.waitFor("the task to end with its tool result", () => {
      const task = client.tasks.get(tid)!;
      return (
        !task.alive &&
        !task.pendingAgentDialog &&
        toolResults(client, tid).length === 1 &&
        task.messages.at(-1)?.type === "assistant"
      );
    });
    assert.deepEqual(replies(), [
      { message: "ending", reply: { action: "cancel" } },
    ]);
    assert.equal(client.tasks.get(tid)!.status, "completed");
    assert.deepEqual(toolResults(client, tid), ['{"action":"cancel"}']);
    assert.deepEqual(rows(client, tid), ["user", "assistant", "assistant"]);
  },
);

// Claude-only: a pending request survives the browser reconnecting.
harnessTest(
  "restores a pending form after reconnecting",
  claude,
  async ({ client, agentType, backend }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(simpleForm("still here")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    client.disconnect();
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();
    assert.deepEqual(await pendingDialog(client, tid), dialog);
    await assertNativeSource(client, backend, tid, dialog.dialog_id);
    client.respondAgentDialog(tid, "submitted", {
      content: { answer: "after" },
    });
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, {
      action: "accept",
      content: { answer: "after" },
    });
  },
);

// Claude-only: a form's draft lives on a pending CLI request.
harnessTest(
  "mirrors an in-progress form between clients and restores it",
  { ...claude, cydoConfig: config("prompt_timeout: 60") },
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit({
        mode: "form",
        message: "Fill this in",
        requestedSchema: {
          type: "object",
          properties: {
            name: { type: "string" },
            flag: { type: "boolean" },
            one: { type: "string", enum: ["r", "g"], default: "r" },
            many: {
              type: "array",
              items: { type: "string", enum: ["a", "b"] },
            },
          },
        },
      }),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.deepEqual(dialog.draft, {});
    assert.ok(dialog.deadline_ms);

    const peer = new HarnessClient();
    const late = new HarnessClient();
    const draftShown = (holder: HarnessClient, draft: object) =>
      holder.waitFor(`draft ${JSON.stringify(draft)}`, () => {
        const shown = holder.tasks.get(tid)?.pendingAgentDialog;
        return shown &&
          isDeepStrictEqual(shown.draft, draft) &&
          !shown.pendingDraftEdit
          ? shown
          : undefined;
      });
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      assert.equal(
        (await pendingDialog(peer, tid)).dialog_id,
        dialog.dialog_id,
      );

      const first = { name: "typed here", one: null };
      client.setAgentDialogDraft(tid, first);
      await draftShown(peer, first);
      // Writing a draft is an edit, so it stops the countdown.
      assert.equal((await draftShown(client, first)).deadline_ms, undefined);
      await peer.waitFor(
        "the countdown to stop for the peer",
        () => !peer.tasks.get(tid)!.pendingAgentDialog!.deadline_ms,
      );

      const second = { ...first, flag: false, many: ["b"], name: "" };
      peer.setAgentDialogDraft(tid, second);
      await draftShown(client, second);
      await draftShown(peer, second);

      await late.waitForTaskList();
      await late.reloadHistory(tid);
      await draftShown(late, second);

      client.disconnect();
      await client.reconnect();
      client.subscribeHistory(tid);
      await client.waitForHistory();
      await draftShown(client, second);

      client.respondAgentDialog(tid, "submitted", {
        content: { name: "sent" },
      });
      for (const holder of [peer, late])
        await holder.waitFor(
          "the form to close",
          () => holder.tasks.get(tid)?.pendingAgentDialog === null,
        );
      await settled(client, tid);
      await peer.reloadHistory(tid);
      assert.equal(peer.tasks.get(tid)!.pendingAgentDialog, null);
      assert.deepEqual(replies()[0]!.reply, {
        action: "accept",
        content: { name: "sent" },
      });
      peer.assertHealthy();
      late.assertHealthy();
    } finally {
      peer.close();
      late.close();
    }
  },
);

// Claude-only: the server asks outside any tool call, and the turn goes on.
harnessTest(
  "offers a pending form's source from a history window that starts after it",
  { ...claude, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType, backend }) => {
    installServer({ ELICIT_TRIGGER: trigger });
    const tid = await client.createTask(
      agentType,
      'reply with "ready"',
      "blank",
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    writeFileSync(trigger, JSON.stringify(simpleForm("before the window")));
    const dialog = await pendingDialog(client, tid);
    client.sendMessage(tid, 'reply with "later"');
    await client.waitForTurnIdle(
      tid,
      (task) =>
        task.messages.filter((message) => message.type === "result").length ===
        2,
    );

    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      const window = await peer.reloadHistory(tid, { maxEvents: 1 });
      const shown = await pendingDialog(peer, tid);
      assert.equal(shown.dialog_id, dialog.dialog_id);
      assert.ok(
        window.historyWindowStart > shown.source_seq!,
        `window ${window.historyWindowStart} holds event ${shown.source_seq}`,
      );
      await assertNativeSource(peer, backend, tid, dialog.dialog_id);
      peer.assertHealthy();
    } finally {
      peer.close();
    }
    client.respondAgentDialog(tid, "cancelled");
    await waitForReplies(client, 1);
  },
);

// Claude-only: URL elicitation as Claude's CLI forwards it.
harnessTest(
  "accepts a link when the user continues",
  claude,
  async ({ client, agentType }) => {
    installServer();
    const url = "https://example.com/auth?x=1";
    const tid = await client.createTask(
      agentType,
      callElicit(urlRequest(url, "continue")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.kind, "url");
    assert.equal(dialog.url, url);
    assert.equal(dialog.message, "Sign in");
    assert.equal(dialog.server, "fx");
    assert.ok(dialog.deadline_ms);
    client.respondAgentDialog(tid, "confirmed");
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "accept" });
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

// Claude-only: the CLI relays the server's completion notice.
harnessTest(
  "continues by itself once the server reports the link completed",
  claude,
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(urlRequest("https://example.com/done", "done"), {
        completeWhen: signal,
      }),
      "blank",
    );
    await pendingDialog(client, tid);
    writeFileSync(signal, "");
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "accept" });
  },
);

// Claude-only: the CLI forwards any parsable URL, whatever its scheme.
harnessTest(
  "cancels a javascript link with a warning",
  claude,
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      callElicit(urlRequest("javascript:alert(1)", "evil")),
      "blank",
    );
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "cancel" });
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame && frame.type === "agent_dialog" && frame.dialog_id,
      ),
    );
    const notice = JSON.stringify(client.tasks.get(tid)!.messages);
    assert.ok(notice.includes("Unsupported MCP request"), notice);
    assert.ok(notice.includes("not an http or https URL"), notice);
  },
);

// Claude-only: error -32042 becomes an elicitation, then a retry of the tool.
harnessTest(
  "retries a tool after the user continues from its URL error",
  claude,
  async ({ client, agentType }) => {
    installServer();
    const tid = await client.createTask(
      agentType,
      `call permissiontool mcp__fx__urlerror ${JSON.stringify({
        elicitations: [urlRequest("https://example.com/a", "needed")],
      })}`,
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.kind, "url");
    assert.deepEqual(toolResults(client, tid), []);
    client.respondAgentDialog(tid, "confirmed");
    await settled(client, tid);
    assert.deepEqual(toolResults(client, tid), ['"succeeded on call 2"']);
  },
);
