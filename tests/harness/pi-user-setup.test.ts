import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { TaskState } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { historyPathForTask } from "../lib/history";
import { endTask } from "../lib/session-lifecycle";

const skillCommand = "/skill:probe args";
const skillBody = "Pi harness expanded skill body sentinel";
const rewriteSubject = "Pi rewrote a CyDo message";

function transcript(task: TaskState) {
  return task.messages.flatMap((message) => {
    if (message.type === "user" && !message.ackState && !message.removed)
      return [
        { role: "user", text: canonicalUserTextFromDisplayMessage(message) },
      ];
    if (message.type !== "assistant") return [];
    const text = (message.blockIds ?? [])
      .map((id) => task.blocks.get(id))
      .flatMap((block) => (block?.type === "text" ? [block.text] : []))
      .join("");
    return text ? [{ role: "assistant", text }] : [];
  });
}

async function waitForReply(client: HarnessClient, tid: number, reply: string) {
  await client.waitForTurnIdle(tid, (task) =>
    transcript(task).some(
      ({ role, text }) => role === "assistant" && text === reply
    )
  );
}

async function waitForRewriteExit(
  client: HarnessClient,
  tid: number,
  cursor: number
) {
  const exitIndex = await client.waitFor("Pi session closes after rewriting the prompt", () => {
    const index = client.frames.findIndex(
      (frame, index) =>
        index >= cursor &&
        "type" in frame &&
        (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
        frame.task.tid === tid &&
        !frame.task.alive
    );
    return index >= 0 ? index : undefined;
  });
  const reload = await client.waitFor("Pi reloads history after the rewrite exit", () =>
    client.frames.slice(exitIndex + 1).some(
      (frame) => "type" in frame && frame.type === "task_history_end" && frame.tid === tid
    ) && client.tasks.get(tid)
  );
  const diagnostics = reload.messages.filter(
    (message) =>
      message.type === "diagnostic" && message.diagnostic?.subject === rewriteSubject
  );
  assert.equal(diagnostics.length, 1, rewriteSubject);
  assert.equal(diagnostics[0]?.diagnostic?.severity, "error");
  assert.deepEqual(diagnostics[0]?.content, [{
    type: "text",
    text: "Pi rewrote this message (a /skill: or prompt-template command, or an extension input hook). CyDo can't track rewritten messages yet; see docs/PI.md.",
  }]);
}

// Pi advertises installed skills to the model through its system prompt.
harnessTest(
  "Pi advertises installed skills",
  { only: ["pi"], because: "Exercises stock Pi's skill catalog." },
  async ({ client }) => {
    const prompt = 'reply with "catalog-confirmed"';
    const tid = await client.createTask("pi", prompt);
    await waitForReply(client, tid, "catalog-confirmed");
    const requests = readMockCapture<{
      userText: string | null;
      systemText: string[];
      stream: boolean;
    }>("anthropic");
    const request = requests.find(
      ({ userText, stream }) => stream && userText?.includes(prompt)
    );
    assert.ok(request, "Expected the Pi turn in the provider capture");
    assert.match(
      request.systemText.join("\n"),
      /Pi harness skill catalog sentinel/
    );
  }
);

// Pi journals a rewritten opener before CyDo shuts down its RPC session.
harnessTest(
  "Pi resumes a rewritten first prompt",
  {
    only: ["pi"],
    because:
      "Exercises stock Pi's skill expansion and first journal registration.",
  },
  async ({ client, backend }) => {
    // All configured entry points wrap the first prompt. Create a draft and
    // remove its test-only type to use the existing raw-message fallback.
    const configDir = join(backend.wsDir, ".cydo");
    mkdirSync(configDir, { recursive: true });
    const types = join(configDir, "task-types.yaml");
    writeFileSync(
      types,
      `user_entry_points:
  skill-test:
    description: Pi skill test draft
    prompt_template: prompts/blank.md
task_types:
  skill-test:
    model_class: large
    output_type: []
`
    );
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    const tid = await client.createTask(
      "pi",
      undefined,
      "skill-test"
    );
    unlinkSync(types);
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await client.reloadHistory(tid);

    const cursor = client.frames.length;
    const correlation = client.sendMessage(tid, skillCommand);
    await waitForRewriteExit(client, tid, cursor);
    const receipts = client.rawFrames
      .map((raw) => raw as { correlation_id?: string; agent_acked?: boolean })
      .filter((frame) => frame.correlation_id === correlation);
    assert.ok(receipts.some((frame) => frame.agent_acked === true));
    const journal = historyPathForTask(tid);

    const prompt = 'reply with "resumed-opener"';
    await client.reloadHistory(tid);
    client.sendMessage(tid, prompt);
    await waitForReply(client, tid, "resumed-opener");
    assert.equal(historyPathForTask(tid), journal);
    const rows = transcript(await client.reloadHistory(tid));
    const expanded = rows.findIndex(
      ({ role, text }) => role === "user" && text.includes(skillBody)
    );
    assert.ok(expanded >= 0, "The expanded first prompt is in history");
    const resumed = rows.findIndex(
      ({ role, text }, index) =>
        index > expanded && role === "user" && text === prompt
    );
    assert.ok(resumed > expanded, "The resume prompt follows the expansion");
    assert.ok(
      rows.slice(resumed + 1).some(
        ({ role, text }) => role === "assistant" && text === "resumed-opener"
      ),
      "The assistant replies to the resume prompt"
    );
  }
);

// Pi expands a steer before reporting it in its RPC queue.
harnessTest(
  "Pi rejects a rewritten steer",
  {
    only: ["pi"],
    because: "Exercises stock Pi's rewriting of an in-flight steer.",
  },
  async ({ client, backend }) => {
    const started = join(backend.wsDir, "skill-test-bash.started");
    const release = join(backend.wsDir, "skill-test-bash.release");
    const command = `touch ${started}; while [ ! -f ${release} ]; do sleep 0.1; done`;
    const tid = await client.createTask(
      "pi",
      `run command ${command}`,
      "direct"
    );
    try {
      await client.waitFor(
        "Pi is running Bash",
        () => existsSync(started) && client.tasks.get(tid)?.turnWorking === true
      );
      const cursor = client.frames.length;
      const correlation = client.seal(
        tid,
        client.tasks.get(tid)!.draftRev,
        skillCommand,
      );
      await client.waitFor("rewritten steer returns to the composer", () =>
        client.frames.slice(cursor).some(
          (frame) =>
            "type" in frame &&
            frame.type === "draft_updated" &&
            frame.tid === tid &&
            frame.op === "return" &&
            frame.prefix === skillCommand,
        ),
      );
      await waitForRewriteExit(client, tid, cursor);
      assert.ok(
        !client.rawFrames.some((raw) => {
          const frame = raw as {
            correlation_id?: string;
            agent_acked?: boolean;
          };
          return (
            frame.correlation_id === correlation && frame.agent_acked === true
          );
        })
      );

    } finally {
      writeFileSync(release, "");
    }
  }
);

function decodeNumericEntities(text: string): string {
  return text.replace(/&#(\d+);/g, (_match, code) =>
    String.fromCharCode(Number(code))
  );
}

function noticeTexts(task: TaskState) {
  return task.messages
    .filter((message) => message.type === "diagnostic")
    .map((message) => ({
      severity: message.diagnostic?.severity,
      subject: message.diagnostic?.subject,
      text: message.content
        .flatMap((block) =>
          block.type === "text" && block.text !== undefined ? [block.text] : []
        )
        .map(decodeNumericEntities)
        .join(""),
    }));
}

// Pi loads user MCP servers, exposes codemode, and guards the mcp__cydo__ namespace.
harnessTest(
  "Pi runs direct MCP and CyDo tools while guarding mcp__cydo__",
  {
    only: ["pi"],
    because:
      "Exercises stock Pi's MCP loader, codemode exposure, and CyDo bridge collision guard.",
  },
  async ({ client }) => {
    // Start the session, then run /mcp so Pi awaits pending MCP connections
    // and tool registration before reporting status.
    const tid = await client.createTask(
      "pi",
      'reply with "mcp-warmup"',
      "direct"
    );
    await waitForReply(client, tid, "mcp-warmup");
    client.sendMessage(tid, "/mcp");
    await client.waitForTurnIdle(tid, (task) =>
      noticeTexts(task).some(
        (notice) =>
          notice.severity === "info" &&
          notice.text.includes("direct: connected") &&
          notice.text.includes("cydo: connected")
      )
    );

    client.sendMessage(tid, "call tool mcp__direct__ping");
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) =>
          block.type === "tool_use" &&
          block.name === "ping" &&
          block.toolServer === "direct" &&
          JSON.stringify(block.result ?? "").includes("direct-ping-result")
      )
    );
    const view = await taskView(client, tid);
    const mcpRow = view.locator(".tool-call", { hasText: "ping" });
    await expect(mcpRow).toBeVisible();
    await expect(mcpRow).toContainText("direct");
    const afterMcp = client.tasks.get(tid)!;
    const guardNotice = noticeTexts(afterMcp).find(
      (notice) =>
        notice.severity === "warning" &&
        notice.text.includes("mcp__cydo__foreign_tool")
    );
    assert.ok(guardNotice, "Expected collision guard warning notice");

    const requests = readMockCapture<{
      userText: string | null;
      stream: boolean;
      tools: { name: string | null }[];
    }>("anthropic");
    const turn = requests.find(
      ({ userText, stream }) =>
        stream && userText?.includes("call tool mcp__direct__ping")
    );
    assert.ok(turn, "Expected provider request for MCP tool call");
    const toolNames = turn.tools.map((tool) => tool.name);
    assert.ok(toolNames.includes("codemode"), `Expected codemode in ${toolNames}`);
    assert.ok(
      !toolNames.includes("mcp__cydo__foreign_tool"),
      `Foreign mcp__cydo__ tool leaked to provider: ${toolNames}`
    );

    // A CyDo workflow tool (AskUserQuestion) still works in the same session.
    client.sendMessage(tid, "call askuserquestion-overview");
    await client.waitFor(
      "AskUserQuestion pending in the same Pi session",
      () => Boolean(client.tasks.get(tid)?.pendingAskUser)
    );
    const questions = client.tasks.get(tid)!.pendingAskUser!.questions;
    client.answerAskUserQuestion(
      tid,
      questions.map((question) => ({
        selectedOptions: [question.options[0]!.label],
      }))
    );
    await client.waitForTurnIdle(tid, (task) => !task.pendingAskUser);
  }
);

// Pi relays extension select dialogs through the composer and settles them cleanly.
harnessTest(
  "Pi relays extension /ask select dialog",
  {
    only: ["pi"],
    because: "Exercises stock Pi extension UI select dialog relay end to end.",
  },
  async ({ client }) => {
    const tid = await client.createTask(
      "pi",
      'reply with "before-ask"',
      "direct"
    );
    await waitForReply(client, tid, "before-ask");

    client.sendMessage(tid, "/ask");
    const dialog = await client.waitFor(
      "pending /ask agent dialog",
      () => client.tasks.get(tid)?.pendingAgentDialog ?? undefined
    );
    assert.equal(dialog.kind, "select");
    assert.deepEqual(dialog.options, ["a", "b"]);
    client.respondAgentDialog(tid, "value", { value: "b" });

    const settled = await client.waitForTurnIdle(tid, (task) => {
      if (task.pendingAgentDialog) return false;
      const notices = noticeTexts(task);
      const hasAnswer = notices.some((notice) =>
        notice.text.includes("answer=b")
      );
      const hasSettlement = notices.some(
        (notice) =>
          notice.subject === "Pi extension dialog" && notice.text === "Answered"
      );
      return hasAnswer && hasSettlement;
    });
    assert.ok(settled);
  }
);

// Pi handles an extension command that kicks off an unawaited foreign turn.
harnessTest(
  "Pi completes a foreign turn started by /kick",
  {
    only: ["pi"],
    because: "Exercises stock Pi extension sendUserMessage foreign runs.",
  },
  async ({ client }) => {
    const tid = await client.createTask(
      "pi",
      'reply with "before-kick"',
      "direct"
    );
    await waitForReply(client, tid, "before-kick");

    client.sendMessage(tid, "/kick");
    await waitForReply(client, tid, "kicked-foreign");
  }
);

async function waitForDiagnosticReload(
  client: HarnessClient,
  tid: number,
  cursor: number,
) {
  const exitIndex = await client.waitFor(
    "Pi session exits after extension input",
    () => {
      const index = client.frames.findIndex(
        (frame, idx) =>
          idx >= cursor &&
          "type" in frame &&
          (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
          frame.task.tid === tid &&
          !frame.task.alive,
      );
      return index >= 0 ? index : undefined;
    },
  );
  return await client.waitFor(
    "Pi reloads history after session exit",
    () =>
      client.frames
        .slice(exitIndex + 1)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_history_end" &&
            frame.tid === tid,
        ) && client.tasks.get(tid),
  );
}

// Pi ends the session with a persisted diagnostic on /replace and resumes the original journal.
harnessTest(
  "Pi ends on /replace with a persisted diagnostic and resumes the original journal",
  {
    only: ["pi"],
    because:
      "Exercises stock Pi ctx.newSession() detection, diagnostic reload persistence, and original journal resume.",
  },
  async ({ client }) => {
    const tid = await client.createTask(
      "pi",
      'reply with "before-replace"',
      "direct",
    );
    await waitForReply(client, tid, "before-replace");
    const journal = historyPathForTask(tid);

    const cursor = client.frames.length;
    client.sendMessage(tid, "/replace");
    const reloaded = await waitForDiagnosticReload(client, tid, cursor);
    const diagnostics = reloaded.messages.filter(
      (message) =>
        message.type === "diagnostic" &&
        message.diagnostic?.subject === "Pi extension replaced the session",
    );
    assert.equal(diagnostics.length, 1);
    assert.equal(diagnostics[0]?.diagnostic?.severity, "error");
    assert.deepEqual(diagnostics[0]?.content, [
      {
        type: "text",
        text: "A Pi extension replaced the session. CyDo can't follow it; resuming continues the original session.",
      },
    ]);

    client.sendMessage(tid, 'reply with "resumed-after-replace"');
    await waitForReply(client, tid, "resumed-after-replace");
    assert.equal(historyPathForTask(tid), journal);

    const beforeEnd = client.frames.length;
    await endTask(client, tid);
    await client.waitFor("history invalidated by the exit", () =>
      client.frames
        .slice(beforeEnd)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === tid,
        ),
    );
    const ended = await client.reloadHistory(tid);
    assert.ok(
      transcript(ended).some(
        ({ role, text }) =>
          role === "assistant" && text === "resumed-after-replace",
      ),
    );
    assert.ok(
      !ended.messages.some(
        (message) =>
          message.diagnostic?.subject === "Pi extension replaced the session",
      ),
    );
  },
);

// Pi detects tree movement from an extension command at the history check.
harnessTest(
  "Pi reloads the diagnostic after an extension navigates the tree",
  {
    only: ["pi"],
    because: "Exercises stock Pi ctx.navigateTree() and persisted diagnostics.",
  },
  async ({ client }) => {
    const tid = await client.createTask(
      "pi",
      'reply with "before-navigate"',
      "direct",
    );
    await waitForReply(client, tid, "before-navigate");
    const cursor = client.frames.length;
    client.sendMessage(tid, "/navigate");

    const reloaded = await waitForDiagnosticReload(client, tid, cursor);
    const diagnostics = reloaded.messages.filter(
      (message) =>
        message.type === "diagnostic" &&
        message.diagnostic?.subject ===
          "Pi extension navigated the session tree",
    );
    assert.equal(diagnostics.length, 1);
    assert.equal(diagnostics[0]?.diagnostic?.severity, "error");
    assert.deepEqual(diagnostics[0]?.content, [
      {
        type: "text",
        text: "A Pi extension navigated the session tree. CyDo can't follow it; resuming continues the original session.",
      },
    ]);
  },
);

// Pi rejects extension user messages queued from an active turn hook.
harnessTest(
  "Pi reloads the diagnostic after an extension queues a user message",
  {
    only: ["pi"],
    because:
      "Exercises stock Pi sendUserMessage() with deliverAs during a turn.",
  },
  async ({ client }) => {
    const tid = await client.createTask(
      "pi",
      'reply with "before-queue"',
      "direct",
    );
    await waitForReply(client, tid, "before-queue");
    client.sendMessage(tid, "/queue-next-turn");
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) =>
        message.content.some(
          (block) => block.type === "text" && block.text === "/queue-next-turn",
        ),
      ),
    );
    const cursor = client.frames.length;
    client.sendMessage(tid, 'reply with "after-queue"');

    const reloaded = await waitForDiagnosticReload(client, tid, cursor);
    const diagnostics = reloaded.messages.filter(
      (message) =>
        message.type === "diagnostic" &&
        message.diagnostic?.subject ===
          "Pi extension queued a message CyDo can't follow",
    );
    assert.equal(diagnostics.length, 1);
    assert.equal(diagnostics[0]?.diagnostic?.severity, "error");
    assert.deepEqual(diagnostics[0]?.content, [
      {
        type: "text",
        text: "A Pi extension queued a user message during a run using sendUserMessage. CyDo can't follow extension-queued user messages; see docs/PI.md.",
      },
    ]);
  },
);
