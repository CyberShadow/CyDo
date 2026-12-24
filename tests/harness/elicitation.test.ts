import assert from "node:assert/strict";
import {
  copyFileSync,
  existsSync,
  readFileSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import type { AgentFormField } from "../../web/src/generated/protocol";
import { HarnessClient } from "../../web/src/headless/client";
import { extractResultText } from "../../web/src/toolResultFields";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { installOpenCodeElicitation } from "../lib/opencode-elicitation";
import { rawSource } from "../lib/raw-source";

const workspace = "/tmp/cydo-test-workspace";
const replyLog = join(workspace, "elicitation-replies.jsonl");
const trigger = join(workspace, "elicitation-trigger.json");
const signal = join(workspace, "elicitation-signal");

const openCode = {
  only: ["opencode"] as ["opencode"],
  because: "Exercises OpenCode's native form lifecycle.",
};

const claudeAndOpenCode = {
  only: ["claude", "opencode"] as ["claude", "opencode"],
  because: "Exercises MCP elicitation through the Claude and OpenCode drivers.",
};

function config(permissions: string) {
  return (agent: string) => `default_agent: ${agent}
log_level: trace
workspaces:
  local:
    root: ${workspace}
    permissions: {${permissions}}
agents:
  ${agent}: {driver: ${agent}}
`;
}

function installServer(agent: string, env: Record<string, string> = {}) {
  if (agent === "opencode") {
    installOpenCodeElicitation(workspace, replyLog, env);
    return;
  }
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

function fixtureTool(agent: string, tool: string) {
  return agent === "opencode" ? `fx_${tool}` : `mcp__fx__${tool}`;
}

function callElicit(
  agent: string,
  params: unknown,
  options: Record<string, string> = {},
) {
  return `call permissiontool ${fixtureTool(agent, "elicit")} ${JSON.stringify({ params, ...options })}`;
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

function triggerElicitation(params: unknown) {
  const pending = trigger + ".pending";
  writeFileSync(pending, JSON.stringify(params));
  renameSync(pending, trigger);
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

async function assertUnsupportedRequest(
  client: HarnessClient,
  tid: number,
  reason: RegExp,
) {
  const notice = await client.waitFor(
    "the unsupported MCP request notice",
    () => {
      for (const frame of client.frames) {
        if (
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "agent/notice"
        )
          return frame.event;
      }
    },
  );
  assert.equal(notice.severity, "warning");
  assert.equal(notice.subject, "Unsupported MCP request");
  assert.match(notice.body, reason);
  assert.ok(
    !client.frames.some(
      (frame) =>
        "type" in frame &&
        frame.type === "agent_dialog" &&
        frame.tid === tid &&
        frame.dialog_id,
    ),
    "the rejected request opened a dialog",
  );
}

/** The text results of the fixture's tool calls, in call order. */
function toolResults(client: HarnessClient, tid: number): string[] {
  return [...(client.tasks.get(tid)?.blocks.values() ?? [])].flatMap(
    (block) => {
      if (
        (block.toolServer !== "fx" && block.name !== "fx_elicit") ||
        !block.result
      )
        return [];
      const text = extractResultText(block.result.content);
      return text === null ? [] : [text];
    },
  );
}

/** Wait for the dialog to close and the fixture's tool call and turn to finish. */
function settled(client: HarnessClient, tid: number) {
  return client.waitForTurnIdle(tid, (task) => {
    const last = task.messages.at(-1);
    return (
      !task.pendingAgentDialog &&
      toolResults(client, tid).length > 0 &&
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
  agent: string,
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
  const nativeEvent = agent === "opencode" ? "form.created" : "control_request";
  for (const part of [nativeEvent, "elicitation", dialogId])
    assert.ok(raw.includes(part), `raw source lacks ${part}: ${raw}`);
}

harnessTest(
  "shows the google-sheets approval form and returns the chosen option",
  {
    ...claudeAndOpenCode,
    claudeProtocol: { expect: ["control_request/elicitation"] },
  },
  async ({ client, agentType, backend }) => {
    installServer(agentType);
    const message =
      'You are about to update values in the spreadsheet **"house-todo"**.\n\n**Range:** `Задачи!B181:F182`';
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, {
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
    assert.equal(Boolean(dialog.can_decline), agentType === "claude");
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
    await assertNativeSource(agentType, client, backend, tid, dialog.dialog_id);
    const openRows = rows(client, tid);
    assert.deepEqual(openRows, oneCall.slice(0, -2));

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
    await client.reloadHistory(tid);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

harnessTest(
  "forwards every form field type and returns the content unchanged",
  claudeAndOpenCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, {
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
            afirst: { type: "string", description: "Only a description" },
            invalidDefault: { type: "string", enum: ["ok"], default: "bad" },
            off: { type: "boolean", default: false },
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
    const fields: AgentFormField[] = [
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
      agentType === "opencode"
        ? { key: "afirst", type: "text", label: "Only a description" }
        : {
            key: "afirst",
            type: "text",
            label: "afirst",
            description: "Only a description",
          },
      {
        key: "invalidDefault",
        type: "choice",
        label: "invalidDefault",
        options: [{ value: "ok", label: "ok" }],
      },
      { key: "off", type: "boolean", label: "off", default: false },
    ];
    assert.deepEqual(dialog.fields, fields);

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
      off: false,
    };
    client.respondAgentDialog(tid, "submitted", { content });
    await settled(client, tid);
    assert.deepEqual(replies()[0]!.reply, { action: "accept", content });
  },
);

harnessTest(
  "returns dismiss to the server",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("dismiss me")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(Boolean(dialog.can_decline), agentType === "claude");
    client.respondAgentDialog(tid, "cancelled");
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "dismiss me", reply: { action: "cancel" } },
    ]);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

harnessTest(
  "keeps a form answerable after dismissing its attention",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("dismiss attention")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.ok(client.tasks.get(tid)!.needsAttention);
    client.send({ type: "dismiss_attention", tid });
    await client.waitFor("dismissed attention with the same form open", () => {
      const task = client.tasks.get(tid)!;
      return (
        !task.needsAttention &&
        task.pendingAgentDialog?.dialog_id === dialog.dialog_id
      );
    });
    const content = { answer: "still answerable" };
    client.respondAgentDialog(tid, "submitted", { content });
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "dismiss attention", reply: { action: "accept", content } },
    ]);
  },
);

// Claude-only: OpenCode has no decline action.
harnessTest(
  "returns decline to the server",
  {
    only: ["claude"],
    because: "OpenCode only supports accepting or cancelling a form.",
  },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("decline me")),
      "blank",
    );
    await pendingDialog(client, tid);
    client.respondAgentDialog(tid, "declined");
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "decline me", reply: { action: "decline" } },
    ]);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

for (const policy of ["allow", "deny"]) {
  harnessTest(
    `shows a form under permission policy ${policy}`,
    { ...claudeAndOpenCode, cydoConfig: config(`policy: ${policy}`) },
    async ({ client, agentType }) => {
      installServer(agentType, { ELICIT_TRIGGER: trigger });
      const tid = await client.createTask(
        agentType,
        'reply with "ready"',
        "blank",
      );
      await client.waitForTurnIdle(tid, (task) =>
        task.messages.some((message) => message.type === "result"),
      );
      const before = rows(client, tid);
      triggerElicitation(simpleForm("while idle"));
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

harnessTest(
  "cancels a form after prompt_timeout",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 1") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("expires")),
      "blank",
    );
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "expires", reply: { action: "cancel" } },
    ]);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

harnessTest(
  "keeps a form open once its countdown is stopped",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 10") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const before = Date.now();
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("take your time")),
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

harnessTest(
  "sends no deadline with prompt_timeout 0",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("forever")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.deadline_ms, undefined);
    client.respondAgentDialog(tid, "cancelled");
    await settled(client, tid);
    assert.deepEqual(replies(), [
      { message: "forever", reply: { action: "cancel" } },
    ]);
  },
);

harnessTest(
  "queues two open forms and starts each countdown when shown",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 60") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, [simpleForm("first"), simpleForm("second")]),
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
    assert.equal(head.message, "first");
    assert.equal(next.message, "second");
    assert.ok(
      next.deadline_ms! >= answeredAt + 60_000,
      `the hidden form's countdown ran: ${next.deadline_ms! - answeredAt}`,
    );
    client.respondAgentDialog(tid, "submitted", {
      content: { answer: `for ${next.message}` },
    });
    await settled(client, tid);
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

harnessTest(
  "removes a form the server withdraws",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("withdrawn"), { cancelWhen: signal }),
      "blank",
    );
    await pendingDialog(client, tid);
    writeFileSync(signal, "");
    await settled(client, tid);
    assert.deepEqual(toolResults(client, tid), ['"withdrawn"']);
    assert.deepEqual(rows(client, tid), oneCall);
  },
);

harnessTest(
  "removes a form on interrupt",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("interrupted")),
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
    const task = client.tasks.get(tid)!;
    const result = task.messages.find((message) => message.type === "result");
    assert.equal(result?.resultData?.endReason, "interrupted");
    assert.equal(task.alive, true);
  },
);

harnessTest(
  "cancels a form issued outside a tool call on interrupt",
  { ...openCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType, { ELICIT_TRIGGER: trigger });
    const tid = await client.createTask(
      agentType,
      'reply with "ready"',
      "blank",
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    const before = rows(client, tid);
    const message = "Form outside a tool call";
    triggerElicitation(simpleForm(message));
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.kind, "form");
    assert.equal(dialog.message, message);
    assert.deepEqual(replies(), []);

    client.interrupt(tid);
    assert.deepEqual(await waitForReplies(client, 1), [
      { message, reply: { action: "cancel" } },
    ]);
    await client.waitForTurnIdle(tid, (task) => !task.pendingAgentDialog);
    assert.deepEqual(rows(client, tid), before);
    await client.reloadHistory(tid);
    assert.deepEqual(rows(client, tid), before);
  },
);

harnessTest(
  "cancels a form on End and lets the turn finish",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("ending")),
      "blank",
    );
    await pendingDialog(client, tid);
    await client.waitForHistory();
    client.closeStdin(tid);
    await client.waitFor(
      "the task to end",
      () => !client.tasks.get(tid)!.alive,
    );
    await client.reloadHistory(tid);
    assert.equal(client.tasks.get(tid)!.pendingAgentDialog, null);
    assert.deepEqual(replies(), [
      { message: "ending", reply: { action: "cancel" } },
    ]);
    assert.equal(client.tasks.get(tid)!.status, "completed");
    assert.deepEqual(toolResults(client, tid), ['{"action":"cancel"}']);
    const expected =
      agentType === "claude" ? ["user", "assistant", "assistant"] : oneCall;
    assert.deepEqual(rows(client, tid), expected);
  },
);

harnessTest(
  "restores a pending form after reconnecting",
  claudeAndOpenCode,
  async ({ client, agentType, backend }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("still here")),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    client.disconnect();
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();
    assert.deepEqual(await pendingDialog(client, tid), dialog);
    await assertNativeSource(agentType, client, backend, tid, dialog.dialog_id);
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

harnessTest(
  "mirrors an in-progress form between clients and restores it",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 60") },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, {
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

harnessTest(
  "offers a pending form's source from a history window that starts after it",
  { ...claudeAndOpenCode, cydoConfig: config("prompt_timeout: 0") },
  async ({ client, agentType, backend }) => {
    installServer(agentType, { ELICIT_TRIGGER: trigger });
    const tid = await client.createTask(
      agentType,
      'reply with "ready"',
      "blank",
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    triggerElicitation(simpleForm("before the window"));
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
      await assertNativeSource(agentType, peer, backend, tid, dialog.dialog_id);
      peer.assertHealthy();
    } finally {
      peer.close();
    }
    client.respondAgentDialog(tid, "cancelled");
    await waitForReplies(client, 1);
  },
);

// Claude and OpenCode: both drivers expose an MCP URL as a dialog.
harnessTest(
  "accepts a link when the user continues",
  claudeAndOpenCode,
  async ({ client, agentType }) => {
    const isOpenCode = agentType === "opencode";
    installServer(agentType);
    const url = isOpenCode
      ? "https://bücher.example/auth?x=1"
      : "https://example.com/auth?x=1";
    const params = urlRequest(url, "continue");
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, params),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(dialog.kind, "url");
    assert.equal(dialog.url, url);
    assert.equal(dialog.message, "Sign in");
    assert.equal(dialog.server, "fx");
    assert.ok(dialog.deadline_ms);
    client.respondAgentDialog(tid, "confirmed");
    await waitForReplies(client, 1);
    await settled(client, tid);
    assert.deepEqual(rows(client, tid), oneCall);
    assert.deepEqual(replies()[0]!.reply, { action: "accept" });
  },
);

for (const [host, url] of Object.entries({
  "a percent-encoded host": "https://%65xample.com/authorize",
  "a short IPv4 host": "http://127.1/authorize",
})) {
  harnessTest(
    `accepts a link with ${host}`,
    openCode,
    async ({ client, agentType }) => {
      installServer(agentType);
      const params = urlRequest(url, "authorize");
      const tid = await client.createTask(
        agentType,
        callElicit(agentType, params),
        "blank",
      );
      const dialog = await pendingDialog(client, tid);
      assert.equal(dialog.kind, "url");
      assert.equal(dialog.url, url);
      client.respondAgentDialog(tid, "confirmed");
      await settled(client, tid);
      assert.deepEqual(replies(), [
        { message: params.message, reply: { action: "accept" } },
      ]);
    },
  );
}

harnessTest(
  "continues by itself once the server reports the link completed",
  claudeAndOpenCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, urlRequest("https://example.com/done", "done"), {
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

// Claude and OpenCode: both forward parsable URLs with unsupported schemes.
harnessTest(
  "cancels a javascript link with a warning",
  claudeAndOpenCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const params = urlRequest("javascript:alert(1)", "evil");
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, params),
      "blank",
    );
    await waitForReplies(client, 1);
    await client.waitForTurnIdle(tid, (task) => !task.pendingAgentDialog);
    assert.deepEqual(replies()[0]!.reply, { action: "cancel" });
    await assertUnsupportedRequest(client, tid, /not an http or https URL/);
  },
);

// Claude-only: error -32042 becomes an elicitation, then a retry of the tool.
harnessTest(
  "retries a tool after the user continues from its URL error",
  {
    only: ["claude"],
    because: "OpenCode does not turn MCP error -32042 into a dialog or retry.",
  },
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      `call permissiontool ${fixtureTool(agentType, "urlerror")} ${JSON.stringify(
        {
          elicitations: [urlRequest("https://example.com/a", "needed")],
        },
      )}`,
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

for (const [choice, answer] of Object.entries({
  "single choice": { type: "string", enum: [] },
  multiselect: { type: "array", items: { type: "string", enum: [] } },
})) {
  harnessTest(
    `cancels a required ${choice} with no options`,
    { ...openCode, cydoConfig: config("prompt_timeout: 0") },
    async ({ client, agentType }) => {
      installServer(agentType);
      const message = `Empty ${choice}`;
      const tid = await client.createTask(
        agentType,
        callElicit(agentType, {
          mode: "form",
          message,
          requestedSchema: {
            type: "object",
            properties: { answer },
            required: ["answer"],
          },
        }),
        "blank",
      );
      assert.deepEqual(await waitForReplies(client, 1), [
        { message, reply: { action: "cancel" } },
      ]);
      await client.waitForTurnIdle(
        tid,
        (task) =>
          toolResults(client, tid).length > 0 &&
          task.messages.some((message) => message.type === "result"),
      );
      await assertUnsupportedRequest(
        client,
        tid,
        /A choice field has no options: answer/,
      );
    },
  );
}

// OpenCode-only: a legacy form can outlive its MCP tool call.
harnessTest(
  "withdraws a form left open after its tool finishes",
  openCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, simpleForm("Form outlives its tool"), {
        finishWhen: signal,
      }),
      "blank",
    );
    await pendingDialog(client, tid);
    writeFileSync(signal, "");
    const result = await client.waitFor(
      "the MCP tool result",
      () => client.toolBlocks(tid, "opencode/fx_elicit")[0]?.result,
    );
    assert.equal(
      extractResultText(result.content),
      '"finished with elicitation pending"',
    );
    await client.waitForTurnIdle(tid, (task) => !task.pendingAgentDialog);
    assert.deepEqual(await waitForReplies(client, 1), [
      { message: "Form outlives its tool", reply: { action: "cancel" } },
    ]);
    assert.equal(client.tasks.get(tid)!.alive, true);
  },
);

// OpenCode-only: its global form event also covers native child sessions.
harnessTest(
  "shows a native child session's MCP form on the owner task",
  openCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const message = "Answer the native child";
    const owner = await client.createTask(
      agentType,
      `spawn task ${callElicit(agentType, simpleForm(message))}`,
      "blank",
    );
    const child = await client.waitFor("native OpenCode child", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.parentTid === owner && task.resourceKind === "opencode_session",
      ),
    );
    const dialog = await pendingDialog(client, owner);
    assert.equal(dialog.message, message);
    assert.equal(dialog.server, "fx");
    const childTid = child.tid;
    assert.ok(childTid);
    assert.ok(!child.pendingAgentDialog);
    const content = { answer: "for the child" };
    client.respondAgentDialog(owner, "submitted", { content });
    assert.deepEqual(await waitForReplies(client, 1), [
      { message, reply: { action: "accept", content } },
    ]);
    const result = await client.waitFor(
      "the native child's MCP result",
      () => client.toolBlocks(childTid, "opencode/fx_elicit")[0]?.result,
    );
    assert.deepEqual(JSON.parse(extractResultText(result.content)!), {
      action: "accept",
      content,
    });
    await client.waitForTurnIdle(owner, (task) => !task.pendingAgentDialog);
  },
);

// OpenCode-only: OpenCode forwards a fractional length in its native form payload.
harnessTest(
  "accepts a form with a fractional minimum length without ending the session",
  openCode,
  async ({ client, agentType }) => {
    installServer(agentType);
    const params = simpleForm("Fractional length");
    const tid = await client.createTask(
      agentType,
      callElicit(agentType, {
        ...params,
        requestedSchema: {
          ...params.requestedSchema,
          properties: { answer: { type: "string", minLength: 1.5 } },
        },
      }),
      "blank",
    );
    const dialog = await pendingDialog(client, tid);
    assert.equal(
      dialog.fields?.find((field) => field.key === "answer")?.min_length,
      1.5,
    );
    const content = { answer: "ab" };
    client.respondAgentDialog(tid, "submitted", { content });
    assert.deepEqual(await waitForReplies(client, 1), [
      { message: params.message, reply: { action: "accept", content } },
    ]);
    await client.waitForTurnIdle(tid, (task) => !task.pendingAgentDialog);
    assert.equal(client.tasks.get(tid)!.alive, true);
  },
);
