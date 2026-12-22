import {
  readCopilotProxyLog,
  readMockCapture,
} from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { messageBadges } from "../../web/src/components/MessageBadges";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import type { SequencedUserReceipt } from "../../web/src/protocol";
import type { DisplayMessage } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { writeTestConfig } from "../lib/config";
import { lookupTaskSession, queryLiveBackendDb } from "../lib/history";
import { harnessTest } from "../lib/harness";
import { liveEventPatches } from "../lib/history-wire";
import { rawSource } from "../lib/raw-source";
import { assistantText, lastAssistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import {
  addPiCompactionHistory,
  initialReply,
  piRetainedReply,
  shortenPiCompactionWindow,
  startIdleTask,
  waitForCompactReady,
} from "../lib/compact";
import {
  assertStaleUndoRefused,
  confirmConversationUndo,
  previewUndo,
  taskFrames,
  waitForUserHistoryAnchor,
} from "./history-actions";

const boundary = ".compact-boundary-message";
const followUpReply = "after-manual-compact";
const notReady =
  "Context can only be compacted while the agent is running and idle";
const followUpPrompt = `Please reply with "${followUpReply}"`;

// Claude's mirror marks the summary after stdout has already emitted it.
harnessTest(
  "shows the Claude compact summary badge live and after replay",
  {
    only: ["claude"],
    because: "Claude uses a transcript mirror to mark its compaction summary",
  },
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    const wireCursor = client.rawFrames.length;
    client.compactTask(tid);
    const view = await taskView(client, tid);
    await expect(view.locator(boundary)).toBeVisible();
    const summary = await client.waitFor("live compact summary", () =>
      client.tasks
        .get(tid)
        ?.messages.find(
          (message) => message.type === "user" && message.isCompactSummary,
        ),
    );
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    const seq = summary.seq;
    assert.ok(typeof seq === "number");
    const frames = taskFrames(client, tid, cursor);
    assert.ok(
      !frames.some(
        (frame) => "type" in frame && frame.type === "task_history_start",
      ),
    );
    assert.deepEqual(
      liveEventPatches(client.rawFrames.slice(wireCursor))
        .filter(({ patch }) => patch.tid === tid && patch.event.isCompactSummary)
        .map(({ patch }) => patch.base),
      [seq],
    );
    assert.ok(
      !frames.some(
        (frame) =>
          "event" in frame &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.subject === "Failed to load session history",
      ),
    );

    const row = view.locator(".message-wrapper", {
      has: view.locator(".user-message.compact-summary-message"),
    });
    const assertBadges = async () => {
      await expect(row.locator(".meta-badge.compact-summary")).toBeVisible();
      await expect(row.locator(".meta-badge.synthetic")).toHaveCount(0);
    };
    await assertBadges();

    const raw = (await rawSource(backend, tid, seq)) as {
      cydo_primary: {
        uuid: string;
        isSynthetic?: boolean;
        isCompactSummary?: boolean;
        is_compact_summary?: boolean;
      };
      cydo_attached: { uuid: string; isCompactSummary?: boolean }[];
    };
    assert.equal(raw.cydo_primary.isSynthetic, true);
    assert.equal(raw.cydo_primary.isCompactSummary, undefined);
    assert.equal(raw.cydo_primary.is_compact_summary, undefined);
    assert.ok(raw.cydo_primary.uuid);
    assert.equal(raw.cydo_attached.length, 1);
    assert.equal(raw.cydo_attached[0]?.uuid, raw.cydo_primary.uuid);
    assert.equal(raw.cydo_attached[0]?.isCompactSummary, true);

    const summarize = (messages: DisplayMessage[]) =>
      messages.map((message) => ({
        type: message.type,
        content: message.content,
        badges: messageBadges(message),
      }));
    const live = summarize(client.tasks.get(tid)!.messages);
    const replay = await client.reloadHistory(tid);
    assert.deepEqual(summarize(replay.messages), live);
    await assertBadges();
  },
);

// Claude supports files-only undo through its live checkpoint rewind.
harnessTest(
  "publishes compact readiness around live files-only undo",
  {
    only: ["claude"],
    because: "Claude supports native file checkpoint rewind",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "read file README.md");
    const view = await taskView(client, tid);
    await expect(lastAssistantText(view, "Done.")).toBeVisible();
    await client.waitForTurnIdle(tid);

    const content = "compact files-only undo checkpoint";
    client.sendMessage(tid, `edit file README.md replace test with ${content}`);
    await expect(
      view.locator(".assistant-message", { hasText: "Done." }),
    ).toHaveCount(2);
    await client.waitForTurnIdle(tid);

    const anchor = await waitForUserHistoryAnchor(client, tid, content);
    const preview = await previewUndo(client, tid, anchor);
    assert.ok("canRevertFiles" in preview && preview.canRevertFiles);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.undoTask(tid, anchor, false, false, true, preview.scope);
    const result = await client.waitForOne("files-only undo result", () =>
      taskFrames(client, tid, cursor).filter(
        (frame) => "type" in frame && frame.type === "undo_result",
      ),
    );
    assert.match(result.output, /^Files rewound to state at message /);
    assert.ok(!("files_skipped" in result));

    const readiness = () =>
      taskFrames(client, tid, cursor).flatMap((frame) =>
        "type" in frame &&
        frame.type === "history_operations" &&
        frame.history_operations.compact
          ? [Boolean(frame.history_operations.compact.ready)]
          : [],
      );
    assert.equal(
      readiness()[0],
      false,
      "undo should withdraw compact readiness",
    );
    await waitForCompactReady(client, tid, true);
    assert.deepEqual(readiness(), [false, true]);
  },
);

function taskErrors(client: HarnessClient, tid: number, cursor: number) {
  return taskFrames(client, tid, cursor).filter(
    (frame) => "type" in frame && frame.type === "error",
  );
}

async function expectCompactRejected(
  client: HarnessClient,
  tid: number,
  reason: string,
  instructions?: string,
) {
  const cursor = client.frames.length;
  const refusal = client.expectServerError(tid, reason);
  client.compactTask(tid, instructions);
  const error = await refusal;
  assert.deepEqual(taskErrors(client, tid, cursor), [error]);
  // A subsequent request on the same connection confirms the transcript
  // after the rejection.
  await client.reloadHistory(tid);
  await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(0);
}

function assertReplayedBoundary(
  messages: DisplayMessage[],
  liveBoundary: DisplayMessage,
) {
  const replayBoundaries = messages.filter(
    (message) => message.type === "compact_boundary",
  );
  assert.ok(liveBoundary.nativeId);
  assert.deepEqual(
    replayBoundaries.map(({ nativeId, compactMetadata }) => ({
      nativeId,
      compactMetadata,
    })),
    [
      {
        nativeId: liveBoundary.nativeId,
        compactMetadata: liveBoundary.compactMetadata,
      },
    ],
  );
  return messages.indexOf(replayBoundaries[0]!);
}

// Antigravity and OpenCode have no manual compaction capability.
harnessTest(
  "compacts an idle task and accepts a follow-up",
  {
    except: ["agy", "opencode"],
    because: "Antigravity and OpenCode have no manual compaction",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType, true);
    const view = await taskView(client, tid);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.compactTask(tid);
    await expect(view.locator(boundary)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    const liveBoundary = client.tasks
      .get(tid)!
      .messages.find((message) => message.type === "compact_boundary");
    assert.ok(liveBoundary);
    if (agentType === "pi") {
      const replay = await client.reloadHistory(tid);
      assertReplayedBoundary(replay.messages, liveBoundary);
      await expect(view.locator(boundary)).toHaveCount(1);
    }
    assert.ok(
      taskFrames(client, tid, cursor).some(
        (frame) =>
          "type" in frame &&
          frame.type === "history_operations" &&
          frame.history_operations.compact !== undefined &&
          !frame.history_operations.compact.ready,
      ),
      "compaction should publish unavailability during its turn",
    );

    client.sendMessage(tid, followUpPrompt);
    await expect(
      view.locator(".user-message:not(.pending)", { hasText: followUpPrompt }),
    ).toBeVisible();
    await expect(lastAssistantText(view, followUpReply)).toHaveText(
      followUpReply,
    );
    await client.waitFor(
      "follow-up prompt after the compaction boundary",
      () => {
        const messages = client.tasks.get(tid)!.messages;
        const compactIndex = messages.findIndex(
          (message) => message.type === "compact_boundary",
        );
        const userIndex = messages.findIndex(
          (message) =>
            message.type === "user" &&
            !message.pending &&
            canonicalUserTextFromDisplayMessage(message) === followUpPrompt,
        );
        return compactIndex >= 0 && userIndex > compactIndex;
      },
    );
    await client.waitForTurnIdle(tid);
    if (agentType === "copilot") {
      await endTask(client, tid);
      const { messages, blocks } = await client.reloadHistory(tid);
      const compactIndex = assertReplayedBoundary(messages, liveBoundary);
      const replyIndex = messages.findIndex(
        (message) =>
          message.type === "assistant" &&
          message.blockIds?.some((id) => blocks.get(id)?.text === initialReply),
      );
      const resultIndex = messages.findIndex(
        (message, index) => index > replyIndex && message.type === "result",
      );
      const followUpIndex = messages.findIndex(
        (message) =>
          message.type === "user" &&
          canonicalUserTextFromDisplayMessage(message) === followUpPrompt,
      );
      assert.ok(replyIndex >= 0 && resultIndex > replyIndex);
      assert.ok(resultIndex < compactIndex && compactIndex < followUpIndex);
    }
    assert.deepEqual(taskErrors(client, tid, cursor), []);
  },
);

// The live driver determines the compaction mechanism and instruction support. OpenCode has no manual compaction.
harnessTest(
  "compacts with the live driver after config reload",
  {
    except: ["agy", "opencode"],
    because: "Antigravity and OpenCode have no manual compaction",
  },
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType, true);
    await waitForCompactReady(client, tid, true);

    const replacement = agentType === "claude" ? "codex" : "claude";
    const cursor = client.frames.length;
    writeTestConfig(
      join(backend.env.HOME!, ".config", "cydo", "config.yaml"),
      `
default_agent: ${agentType}
log_level: trace
workspaces:
  local:
    root: ${backend.wsDir}
agents:
  ${agentType}:
    driver: ${replacement}
`,
    );
    await client.waitFor("reloaded driver under the same agent name", () =>
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "agents_list" &&
            frame.agents.some(
              (agent) =>
                agent.name === agentType && agent.driver === replacement,
            ),
        ),
    );

    const task = await client.reloadHistory(tid);
    assert.ok(task.alive);
    const compact = task.historyOperations?.compact;
    assert.equal(
      compact?.mechanism,
      {
        claude: "claude_command",
        codex: "codex_native",
        pi: "pi_native",
        copilot: "copilot_native",
        agy: undefined,
        opencode: undefined,
      }[agentType],
    );
    assert.equal(compact?.ready, true);
    assert.equal(Boolean(compact?.instructions), agentType !== "codex");

    if (agentType === "codex") {
      await expectCompactRejected(
        client,
        tid,
        "This agent can't compact with focus instructions",
        "Keep COMPACT_FOCUS_MARKER",
      );
    }

    const requestCursor = client.frames.length;
    client.compactTask(
      tid,
      agentType === "codex" ? undefined : "Keep COMPACT_FOCUS_MARKER",
    );
    await expect((await taskView(client, tid)).locator(boundary)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    assert.deepEqual(taskErrors(client, tid, requestCursor), []);
  },
);

const configuredCompactAgent = "compact-reload-agent";
const taskModeReminder = "Post-compaction task mode reminder";

const reminderCarrier = "the carrier";

async function finishReminderCarrier(
  client: HarnessClient,
  tid: number,
  wsDir: string,
  receiptCursor: number,
  expectedReply = "rearmed-reminder-observed",
) {
  await client.waitFor("Codex acknowledges the task-mode reminder", () =>
    client.rawFrames.slice(receiptCursor).some((frame) => {
      const receipt = frame as Partial<SequencedUserReceipt>;
      const event = receipt.unconfirmedUserEvent;
      return (
        receipt.tid === tid &&
        receipt.agent_acked === true &&
        event &&
        "text" in event &&
        event.text?.startsWith(`[SYSTEM: ${taskModeReminder}]`)
      );
    }),
  );
  const release = join(wsDir, "rearmed-reminder.release");
  writeFileSync(release, "");
  try {
    await expect(
      lastAssistantText(await taskView(client, tid), expectedReply),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
  } finally {
    rmSync(release, { force: true });
  }
}

for (const {
  driver,
  title,
  because,
  reloadedAgent,
  mechanism,
} of [
  {
    driver: "codex",
    title:
      "compacts a live Codex task after its configured agent is removed",
    because: "Codex uses native compaction on its live thread",
    reloadedAgent: "compact-replacement-agent",
    mechanism: "codex_native",
  },
  {
    driver: "pi",
    title:
      "compacts a live Pi task without a role reminder after its configured agent is removed",
    because: "Pi keeps task-mode prompts in its developer prompt",
    reloadedAgent: "compact-replacement-agent",
    mechanism: "pi_native",
  },
  {
    driver: "copilot",
    title:
      "compacts a live Copilot task without a role reminder after its configured agent is removed",
    because: "Copilot keeps task-mode prompts in its developer prompt",
    reloadedAgent: "compact-replacement-agent",
    mechanism: "copilot_native",
  },
  {
    driver: "claude",
    title:
      "compacts a live Claude task without a role reminder after its configured driver changes to Codex",
    because: "Claude keeps task-mode prompts in its developer prompt",
    reloadedAgent: configuredCompactAgent,
    mechanism: "claude_command",
  },
] as const) {
  // The live driver's task-mode behavior must survive changes to the agent catalog.
  harnessTest(
    title,
    {
      only: [driver],
      because,
      cydoConfig: `
default_agent: ${driver}
workspaces:
  local: {root: /tmp/cydo-test-workspace}
agents:
  ${driver}: {driver: ${driver}}
  ${configuredCompactAgent}: {driver: ${driver}}
`,
    },
    async ({ client, backend }) => {
      if (driver === "pi") shortenPiCompactionWindow();
      const tid = await client.createTask(
        configuredCompactAgent,
        `Please reply with "${initialReply}"`,
        "sysprompt_mode_a",
      );
      const view = await taskView(client, tid);
      await expect(lastAssistantText(view, initialReply)).toBeVisible();
      await client.waitForTurnIdle(tid);
      if (driver === "pi") await addPiCompactionHistory(client, tid);
      await waitForCompactReady(client, tid, true);

      const reloadCursor = client.frames.length;
      writeTestConfig(
        join(backend.env.HOME!, ".config", "cydo", "config.yaml"),
        `
default_agent: ${driver}
log_level: trace
workspaces:
  local:
    root: ${backend.wsDir}
agents:
  ${driver}: {driver: ${driver}}
  ${reloadedAgent}: {driver: codex}
`,
      );
      await client.waitFor("reloaded agent catalog", () =>
        client.frames
          .slice(reloadCursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "agents_list" &&
              frame.agents.some(
                ({ name, driver }) =>
                  name === reloadedAgent && driver === "codex",
              ) &&
              (reloadedAgent === configuredCompactAgent ||
                frame.agents.every(
                  ({ name }) => name !== configuredCompactAgent,
                )),
          ),
      );
      const task = await client.reloadHistory(tid);
      assert.ok(task.alive);
      assert.equal(task.historyOperations?.compact?.mechanism, mechanism);
      assert.equal(task.historyOperations?.compact?.ready, true);

      const cursor = client.frames.length;
      const diagnostics = () =>
        taskFrames(client, tid, cursor).filter(
          (frame) =>
            "event" in frame &&
            frame.event.type === "cydo/task_diagnostic" &&
            frame.event.subject ===
              "Failed to deliver post-compaction reminder",
        );
      client.compactTask(tid);
      await expect(view.locator(boundary)).toHaveCount(1);
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);
      assert.equal(client.systemMessages(tid, taskModeReminder).length, 0);
      assert.deepEqual(diagnostics(), []);
      assert.deepEqual(taskErrors(client, tid, cursor), []);
    },
  );
}

function liveClaudePid(backendPid: number): number {
  const children = readFileSync(
    `/proc/${backendPid}/task/${backendPid}/children`,
    "utf8",
  )
    .trim()
    .split(/\s+/)
    .filter(Boolean);
  const [claudePid, ...otherClaudePids] = children.map(Number).filter((pid) => {
    try {
      return readFileSync(`/proc/${pid}/cmdline`, "utf8")
        .split("\0")
        .includes("--input-format");
    } catch (error) {
      // A one-shot title process can exit during the scan.
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "ENOENT" || code === "ESRCH") return false;
      throw error;
    }
  });
  assert.ok(
    claudePid && otherClaudePids.length === 0,
    "expected one Claude process",
  );
  return claudePid;
}

// Claude alone parses slash commands from its stream-JSON user input.
harnessTest(
  "sends slash prompts literally and compacts the same Claude session",
  { only: ["claude"], because: "Claude parses native slash commands" },
  async ({ client, agentType, backend }) => {
    const isSessionStart = (block: string) =>
      block.startsWith("[SYSTEM: Session start:") &&
      block.includes(`Please reply with "${initialReply}"`);
    type CapturedRequest = {
      model: string;
      stream: boolean;
      lastUserTextBlocks: string[];
      priorUserTextBlocks: string[];
    };
    const conversationRequests = () =>
      readMockCapture<CapturedRequest>("anthropic").filter(
        (request) =>
          request.stream &&
          (request.lastUserTextBlocks.some(isSessionStart) ||
            request.priorUserTextBlocks.some(isSessionStart)),
      );

    const tid = await startIdleTask(client, agentType);
    const { sessionId } = lookupTaskSession(tid);
    const pid = liveClaudePid(backend.pid);
    const initialRequest = conversationRequests().find((request) =>
      request.lastUserTextBlocks.some(isSessionStart),
    );
    assert.ok(initialRequest, "expected the initial prompt in the API capture");

    for (const prompt of [
      "/clear",
      "/model haiku",
      'Please reply with "after-literal-model-command"',
    ]) {
      const requestCursor = conversationRequests().length;
      const frameCursor = client.frames.length;
      client.sendMessage(tid, prompt);
      await client.waitFor(`Claude finishes the turn for ${prompt}`, () =>
        taskFrames(client, tid, frameCursor).some(
          (frame) => "event" in frame && frame.event.type === "turn/result",
        ),
      );
      await client.waitForTurnIdle(tid);
      const request = conversationRequests()
        .slice(requestCursor)
        .find((request) => request.lastUserTextBlocks.includes(prompt));
      assert.ok(
        request,
        `expected verbatim ${prompt} in an API user text block`,
      );
      assert.equal(request.model, initialRequest.model);
      assert.equal(lookupTaskSession(tid).sessionId, sessionId);
      assert.equal(liveClaudePid(backend.pid), pid);
    }

    await waitForCompactReady(client, tid, true);
    client.compactTask(tid);
    await expect((await taskView(client, tid)).locator(boundary)).toContainText(
      "[manual]",
    );
    await client.waitForTurnIdle(tid);
    assert.equal(lookupTaskSession(tid).sessionId, sessionId);
    assert.equal(liveClaudePid(backend.pid), pid);
  },
);

// Only Claude's native /compact command takes focus instructions.
harnessTest(
  "compacts with focus instructions",
  { only: ["claude"], because: "Claude accepts focus instructions" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const compact = await waitForCompactReady(client, tid, true);
    assert.equal(compact.instructions, true);

    const instructions = "Keep COMPACT_FOCUS_MARKER";
    const command = `/compact ${instructions}`;
    const cursor = client.frames.length;
    client.compactTask(tid, instructions);
    const view = await taskView(client, tid);
    const recoveredRows = () =>
      client.tasks.get(tid)!.messages.filter(
        (message) =>
          message.type === "user" &&
          message.localCommandRecovery?.command === command,
      );
    const row = await client.waitFor(
      "recovered compact command echo",
      () => recoveredRows()[0],
    );
    assert.ok(!row.pending);
    assert.ok(!row.ackState);
    assert.ok(!row.isProvisional);
    await expect(
      view.locator(".user-message:not(.synthetic-message)", {
        hasText: instructions,
      }),
    ).toBeVisible();
    await expect(view.locator(boundary)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    const rows = recoveredRows();
    assert.equal(rows.length, 1);
    assert.ok(!rows[0]!.pending);
    assert.ok(!rows[0]!.ackState);
    assert.ok(!rows[0]!.isProvisional);
    // strengthen: the recovered compact command is visibly settled.
    await expect(
      view.locator(".user-message:not(.pending):not(.synthetic-message)", {
        hasText: instructions,
      }),
    ).toBeVisible();
    assert.deepEqual(taskErrors(client, tid, cursor), []);
  },
);

// Pi forwards focus instructions to its model provider's summary request.
harnessTest(
  "forwards Pi compaction focus instructions to the summarizer",
  { only: ["pi"], because: "Pi includes focus in the provider summary prompt" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType, true);
    const compact = await waitForCompactReady(client, tid, true);
    assert.equal(compact.mechanism, "pi_native");
    assert.equal(compact.instructions, true);

    const focus = "Keep PI_COMPACT_FOCUS_MARKER";
    const cursor = client.frames.length;
    client.compactTask(tid, focus);
    await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    assert.deepEqual(taskErrors(client, tid, cursor), []);

    const requests = readMockCapture<{ userText: string | null }>("anthropic");
    const summaries = requests.filter(({ userText }) =>
      userText?.includes("Create a structured context checkpoint summary"),
    );
    assert.equal(summaries.length, 1);
    assert.match(
      summaries[0]!.userText!,
      /\nAdditional focus: Keep PI_COMPACT_FOCUS_MARKER$/,
    );
  },
);

// Codex's native compaction RPC has no instructions field.
harnessTest(
  "rejects focus instructions for Codex",
  {
    only: ["codex"],
    because: "Codex compaction accepts no focus instructions",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const compact = await waitForCompactReady(client, tid, true);
    assert.equal(compact.instructions ?? false, false);
    await expectCompactRejected(
      client,
      tid,
      "This agent can't compact with focus instructions",
      "x",
    );
  },
);

// Claude and Codex expose a compact operation whose readiness changes mid-turn. OpenCode has no manual compaction.
harnessTest(
  "rejects compaction while an agent waits for an answer",
  {
    except: ["copilot", "pi", "agy", "opencode"],
    because: "Requires Claude or Codex manual compaction readiness. OpenCode has no manual compaction.",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);
    client.sendMessage(tid, "call askuserquestion-multi Which regions?");
    await client.waitFor(
      "pending AskUserQuestion",
      () => client.tasks.get(tid)?.pendingAskUser ?? undefined,
    );
    await waitForCompactReady(client, tid, false);
    await expectCompactRejected(client, tid, notReady);
    assert.ok(client.tasks.get(tid)?.pendingAskUser);

    client.answerAskUserQuestion(tid, [{ selectedOptions: ["East"] }]);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(0);
  },
);

// The Pi provider fixture holds a regular turn open until the test releases it.
harnessTest(
  "rejects compaction during a streaming Pi turn",
  { only: ["pi"], because: "The Pi mock provider can hold an in-flight reply" },
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.sendMessage(tid, "pi hold compact-readiness");
    try {
      await client.waitFor("Pi turn starts", () =>
        taskFrames(client, tid, cursor).some(
          (frame) => "event" in frame && frame.event.type === "turn/working",
        ),
      );
      await waitForCompactReady(client, tid, false);
      await expectCompactRejected(client, tid, notReady);
    } finally {
      writeFileSync(join(backend.wsDir, "pi-compact-readiness.release"), "");
    }
    await expect(
      lastAssistantText(await taskView(client, tid), "Released compact-readiness"),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
  },
);

// The Claude process can be paused to hold the interval between End and exit.
harnessTest(
  "withdraws compact readiness while the session is ending",
  { only: ["claude"], because: "Claude uses a dedicated stdin-driven process" },
  async ({ client, agentType, backend }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const claudePid = liveClaudePid(backend.pid);

    process.kill(claudePid, "SIGSTOP");
    try {
      const cursor = client.frames.length;
      client.closeStdin(tid);
      await client.waitFor(
        "compact readiness withdrawn before exit",
        () => {
          const task = client.tasks.get(tid);
          return (
            task?.alive &&
            task.ending &&
            taskFrames(client, tid, cursor).some(
              (frame) =>
                "type" in frame &&
                frame.type === "history_operations" &&
                frame.history_operations.compact !== undefined &&
                !frame.history_operations.compact.ready,
            )
          );
        },
      );
    } finally {
      process.kill(claudePid, "SIGCONT");
    }

    await client.waitFor(
      "ending session exits",
      () => client.tasks.get(tid)?.alive === false,
    );
  },
);

// Supported drivers expose Compact even after the session ends. OpenCode lacks manual compaction.
harnessTest(
  "rejects compaction after the task ends",
  {
    except: ["agy", "opencode"],
    because: "Antigravity and OpenCode have no manual compaction",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);
    await endTask(client, tid);
    const compact = await waitForCompactReady(client, tid, false);
    if (agentType === "pi") {
      assert.equal(compact.mechanism, "pi_native");
      assert.equal(compact.instructions, true);
    }
    if (agentType === "copilot") {
      assert.equal(compact.mechanism, "copilot_native");
      assert.equal(compact.instructions, true);
    }
    await expectCompactRejected(client, tid, notReady);
    assert.equal(client.tasks.get(tid)?.alive, false);
  },
);

// Antigravity and OpenCode publish history operations without manual compaction.
harnessTest(
  "omits and rejects unsupported compaction",
  {
    only: ["agy", "opencode"],
    because: "CyDo does not support manual compaction for Antigravity or OpenCode",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const operations = await client.waitFor(
      "published history operations",
      () => client.tasks.get(tid)?.historyOperations ?? undefined,
    );
    assert.equal(operations.compact, undefined);
    await expectCompactRejected(
      client,
      tid,
      "This agent can't compact its context",
    );
  },
);

for (const { title, entryPoint } of [
  {
    title: "refuses an Undo scope opened before Codex manual compaction",
    entryPoint: "agentic",
  },
  {
    title: "refuses a stale Codex Undo scope with a task-mode reminder pending",
    entryPoint: "sysprompt_mode_a",
  },
]) {
  // Codex Undo scopes protect native rollback across manual compaction.
  harnessTest(
    title,
    {
      only: ["codex"],
      because: "Codex uses native compaction and thread rollback",
    },
    async ({ client, agentType }) => {
      const tid = await client.createTask(
        agentType,
        `Please reply with "${initialReply}"`,
        entryPoint,
      );
      const view = await messageListView(client, tid);
      await expect(lastAssistantText(view, initialReply)).toBeVisible();
      await client.waitForTurnIdle(tid);

      const target = "compact-undo-target";
      client.sendMessage(tid, `Please reply with "${target}"`);
      const anchor = await waitForUserHistoryAnchor(client, tid, target);
      await expect(lastAssistantText(view, target)).toBeVisible();
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);

      const original = await previewUndo(client, tid, anchor);
      assert.equal(original.kind, "codex_turns");
      assert.equal(original.messagesRemoved, 1);

      client.compactTask(tid);
      await expect(view.locator(boundary)).toHaveCount(1);
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);

      await assertStaleUndoRefused(client, tid, original);
      await expect(lastAssistantText(view, target)).toBeVisible();
      await expect(view.locator(boundary)).toHaveCount(1);

      const fresh = await previewUndo(client, tid, anchor);
      assert.equal(fresh.kind, original.kind);
      assert.equal(fresh.messagesRemoved, original.messagesRemoved);
      assert.notEqual(fresh.scope, original.scope);
      await confirmConversationUndo(client, tid, fresh);

      await expect(lastAssistantText(view, initialReply)).toBeVisible();
      await expect(assistantText(view, target)).toHaveCount(0);
      await expect(
        view.locator(".message.user-message", { hasText: target }),
      ).toHaveCount(0);
      await expect(view.locator(boundary)).toHaveCount(0);
      assert.equal(client.systemMessages(tid, taskModeReminder).length, 0);
    },
  );
}

// Codex, Pi, and Copilot queue prompts behind native compaction.
harnessTest(
  "delivers a message submitted alongside native compaction",
  {
    only: ["codex", "pi", "copilot"],
    because: "Codex, Pi, and Copilot queue prompts during native compaction",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType, true);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.compactTask(tid);
    client.sendMessage(tid, followUpPrompt);

    const view = await taskView(client, tid);
    await expect(view.locator(boundary)).toBeVisible();
    await expect(lastAssistantText(view, followUpReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    const task = client.tasks.get(tid)!;
    const compactIndex = task.messages.findIndex(
      (message) => message.type === "compact_boundary",
    );
    const userIndex = task.messages.findIndex(
      (message) =>
        message.type === "user" &&
        !message.pending &&
        canonicalUserTextFromDisplayMessage(message) === followUpPrompt,
    );
    assert.ok(compactIndex >= 0 && userIndex > compactIndex);
    assert.deepEqual(
      taskFrames(client, tid, cursor).filter(
        (frame) =>
          "type" in frame &&
          frame.type === "draft_updated" &&
          frame.op === "return",
      ),
      [],
      "The compact follow-up should stay delivered",
    );
  },
);

for (const queued of [true, false]) {
  // Codex embeds the role prompt in the conversation.
  harnessTest(
    queued
      ? "steers the Codex task-mode reminder into a user turn queued during Compact"
      : "holds the Codex task-mode reminder until a user turn after Compact",
    { only: ["codex"], because: "Codex has no developer prompt support" },
    async ({ client, agentType, backend }) => {
      const tid = await client.createTask(
        agentType,
        `Please reply with "${initialReply}"`,
        "sysprompt_mode_a",
      );
      const view = await taskView(client, tid);
      await expect(lastAssistantText(view, initialReply)).toBeVisible();
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);

      const cursor = client.frames.length;
      const receiptCursor = client.rawFrames.length;
      client.compactTask(tid);
      if (queued) client.sendMessage(tid, reminderCarrier);
      await expect(view.locator(boundary)).toHaveCount(1);
      if (!queued) {
        await client.waitForTurnIdle(tid);
        await waitForCompactReady(client, tid, true);
        assert.equal(client.systemMessages(tid, taskModeReminder).length, 0);
        client.sendMessage(tid, reminderCarrier);
      }
      await finishReminderCarrier(client, tid, backend.wsDir, receiptCursor);

      const task = client.tasks.get(tid)!;
      const { messages } = task;
      const compactIndex = messages.findIndex(
        (message) => message.type === "compact_boundary",
      );
      const carrierIndex = messages.findIndex(
        (message) =>
          message.type === "user" &&
          !message.pending &&
          canonicalUserTextFromDisplayMessage(message) === reminderCarrier,
      );
      const reminders = client.systemMessages(task, taskModeReminder);
      assert.equal(reminders.length, 1);
      const reminderIndex = messages.indexOf(reminders[0]!);
      assert.ok(compactIndex >= 0 && compactIndex < carrierIndex);
      assert.ok(carrierIndex < reminderIndex);
      const results = messages
        .slice(compactIndex + 1)
        .filter((message) => message.type === "result");
      assert.deepEqual(
        results.map((message) => message.resultData?.isError),
        [false, false],
        "Compact and the carrier each finish once",
      );
      assert.ok(messages.indexOf(results[0]!) < carrierIndex);
      assert.ok(messages.indexOf(results[1]!) > reminderIndex);
      assert.deepEqual(taskErrors(client, tid, cursor), []);
    },
  );
}

// Codex embeds the task role and needs a reminder after compaction.
harnessTest(
  "restores the live Codex task role after its configured driver changes",
  {
    only: ["codex"],
    because: "Codex embeds task-mode prompts in user messages",
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      `Please reply with "${initialReply}"`,
      "sysprompt_mode_a",
    );
    const view = await taskView(client, tid);
    const reminder = "Post-compaction task mode reminder";
    await expect(lastAssistantText(view, initialReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    client.compactTask(tid);
    await expect(view.locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    assert.equal(client.systemMessages(tid, reminder).length, 0);
    const firstReceiptCursor = client.rawFrames.length;
    client.sendMessage(tid, reminderCarrier);
    await finishReminderCarrier(client, tid, backend.wsDir, firstReceiptCursor);

    const cursor = client.frames.length;
    writeTestConfig(
      join(backend.env.HOME!, ".config", "cydo", "config.yaml"),
      `
default_agent: ${agentType}
log_level: trace
workspaces:
  local:
    root: ${backend.wsDir}
agents:
  ${agentType}:
    driver: claude
`,
    );
    await client.waitFor("configured agent now uses Claude", () =>
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "agents_list" &&
            frame.agents.some(
              (agent) => agent.name === agentType && agent.driver === "claude",
            ),
        ),
    );
    const task = await client.reloadHistory(tid);
    assert.ok(task.alive);
    assert.equal(task.historyOperations?.compact?.mechanism, "codex_native");
    assert.equal(task.historyOperations?.compact?.ready, true);
    assert.equal(client.systemMessages(task, reminder).length, 1);

    client.compactTask(tid);
    await expect(view.locator(boundary)).toHaveCount(2);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    assert.equal(client.systemMessages(tid, reminder).length, 1);
    const secondReceiptCursor = client.rawFrames.length;
    client.sendMessage(tid, "the second carrier");
    await finishReminderCarrier(
      client,
      tid,
      backend.wsDir,
      secondReceiptCursor,
      "second-reminder-observed",
    );

    const compactedTask = client.tasks.get(tid)!;
    const reminders = client.systemMessages(compactedTask, reminder);
    assert.equal(
      reminders.length,
      2,
      "the carrier after the second Compact receives one task-mode reminder",
    );
    const messages = compactedTask.messages;
    const boundaries = messages.filter(
      (message) => message.type === "compact_boundary",
    );
    assert.equal(boundaries.length, 2, "two compaction boundaries");
    const boundaryIndex = messages.indexOf(boundaries[1]!);
    assert.ok(messages.indexOf(reminders[0]!) < boundaryIndex);
    assert.ok(messages.indexOf(reminders[1]!) > boundaryIndex);
  },
);

// Each supported driver sends a provider request for its compaction summary. OpenCode lacks manual compaction.
harnessTest(
  "preserves the task report when manual compaction fails",
  {
    except: ["agy", "opencode"],
    because: "Antigravity and OpenCode do not send manual compaction summary requests",
  },
  async ({ client, agentType, backend }) => {
    if (agentType === "pi") shortenPiCompactionWindow();
    const marker = "COMPACT_FAILURE_FIXTURE";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${initialReply}". ${marker}`,
    );
    await expect(
      lastAssistantText(await taskView(client, tid), initialReply),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    if (agentType === "pi") await addPiCompactionHistory(client, tid);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.compactTask(tid, agentType === "claude" ? marker : undefined);
    await client.waitFor("native compaction failure in the transcript", () =>
      taskFrames(client, tid, cursor).some(
        (frame) =>
          "event" in frame &&
          ((frame.event.type === "turn/result" && frame.event.is_error) ||
            (frame.event.type === "agent/command_output" &&
              frame.event.text.includes("COMPACT_PROBE_REFUSED"))),
      ),
    );
    if (agentType === "pi" || agentType === "copilot") {
      const failed = taskFrames(client, tid, cursor).find(
        (frame) => "event" in frame && frame.event.type === "turn/result",
      );
      assert.ok(
        failed && "event" in failed && failed.event.type === "turn/result",
      );
      assert.equal(failed.event.is_error, true);
      assert.match(
        failed.event.errors?.join("\n") ?? "",
        /COMPACT_PROBE_REFUSED/,
      );
      await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(0);
    }
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    await endTask(client, tid);

    const [task] = queryLiveBackendDb<{ status: string; result_text: string }>(
      `${backend.workDir}/data/cydo/cydo.db`,
      `SELECT status, result_text FROM tasks WHERE tid = ${tid}`,
    );
    assert.deepEqual(task, {
      status: "completed",
      result_text: agentType === "pi" ? piRetainedReply : initialReply,
    });
  },
);

async function copilotResponseGate(name: string, method: "GET" | "POST") {
  const response = await fetch(
    new URL(`/response-gate/${name}`, process.env.HTTPS_PROXY!),
    { method, signal: AbortSignal.timeout(30_000) },
  );
  assert.equal(response.status, 204);
}

// The Copilot proxy logs the focus received by the native summarizer.
harnessTest(
  "forwards Copilot compaction focus instructions to the summarizer",
  { only: ["copilot"], because: "Uses the Copilot proxy summary request log" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const logStart = readCopilotProxyLog().length;
    const cursor = client.frames.length;
    const focus = "Keep COPILOT_COMPACT_FOCUS_MARKER";
    client.compactTask(tid, focus);
    await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    const requests = readCopilotProxyLog()
      .slice(logStart)
      .flatMap((line) => {
        const match = line.match(/\] \S+ compaction summary request focus=(.*)$/);
        return match ? [JSON.parse(match[1]!)] : [];
      });
    assert.deepEqual(requests, [focus]);
    assert.deepEqual(taskErrors(client, tid, cursor), []);
  },
);

// The Copilot proxy holds the model reply while the turn is active.
harnessTest(
  "rejects compaction during a streaming Copilot turn",
  { only: ["copilot"], because: "Uses the Copilot proxy response gate" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const gate = "compact-readiness";
    client.sendMessage(tid, `${followUpPrompt} copilot-response-gate=${gate}`);
    await copilotResponseGate(gate, "GET");
    try {
      await waitForCompactReady(client, tid, false);
      await expectCompactRejected(client, tid, notReady);
    } finally {
      await copilotResponseGate(gate, "POST");
    }
    await expect(
      lastAssistantText(await taskView(client, tid), followUpReply),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
  },
);

// The Copilot proxy holds the summary response until Stop has settled the run.
harnessTest(
  "stops a Copilot compaction",
  { only: ["copilot"], because: "Uses the Copilot proxy summary response gate" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    await waitForCompactReady(client, tid, true);

    const gate = "compact-stop";
    const cursor = client.frames.length;
    client.compactTask(tid, `copilot-response-gate=${gate}`);
    await copilotResponseGate(gate, "GET");
    try {
      await waitForCompactReady(client, tid, false);
      client.interrupt(tid);
      const result = await client.waitForOne("compaction result after Stop", () =>
        taskFrames(client, tid, cursor).flatMap((frame) =>
          "event" in frame && frame.event.type === "turn/result"
            ? [frame.event]
            : [],
        ),
      );
      assert.equal(result.end_reason, "interrupted");
      assert.ok(!result.is_error);
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);
      await expect((await taskView(client, tid)).locator(boundary)).toHaveCount(0);
      assert.deepEqual(taskErrors(client, tid, cursor), []);
    } finally {
      await copilotResponseGate(gate, "POST");
    }
  },
);

// The Copilot proxy keeps native compaction pending during Undo confirmation.
harnessTest(
  "refuses scoped undo during Copilot compaction",
  {
    only: ["copilot"],
    because: "Uses the Copilot proxy summary response gate",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const view = await messageListView(client, tid);
    const target = "copilot-busy-undo-target";
    client.sendMessage(tid, `Please reply with "${target}"`);
    const anchor = await waitForUserHistoryAnchor(client, tid, target);
    await expect(lastAssistantText(view, target)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    const preview = await previewUndo(client, tid, anchor);
    assert.ok(preview.scope);

    const gate = "compact-scoped-undo";
    const cursor = client.frames.length;
    client.compactTask(tid, `copilot-response-gate=${gate}`);
    let heldCursor: number;
    try {
      await copilotResponseGate(gate, "GET");
      await waitForCompactReady(client, tid, false);
      await client.waitFor(
        "Copilot is processing the compaction",
        () => client.tasks.get(tid)?.isProcessing,
      );
      const reason = "Copilot history cannot be changed during compaction";
      await client.waitFor(
        "Fork and Undo are refused during compaction",
        () => {
          const task = client.tasks.get(tid);
          const refusals = task?.actionRefusals;
          const operations = task?.historyOperations;
          return (
            refusals?.fork === reason &&
            refusals.undo === reason &&
            operations?.fork.user === "copilot_native" &&
            operations.undo.user === "copilot_native"
          );
        },
      );

      const refusal = client.expectServerError(tid, reason);
      client.undoTask(tid, preview.anchor, false, true, false, preview.scope);
      await refusal;
      const task = client.tasks.get(tid)!;
      assert.ok(task.alive && task.isProcessing && !task.ending);
      heldCursor = client.frames.length;
    } finally {
      await copilotResponseGate(gate, "POST");
    }

    await expect(view.locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    const frames = client.frames.slice(heldCursor);
    const resultIndex = frames.findIndex(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "turn/result",
    );
    assert.ok(resultIndex >= 0, "Copilot published the compaction result");
    assert.ok(
      frames
        .slice(0, resultIndex)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            frame.task.action_refusals?.fork == null &&
            frame.task.action_refusals?.undo == null,
        ),
      "The catalog admits Fork and Undo before the compaction result",
    );
    await expect(assistantText(view, target)).toBeVisible();
    assert.ok(
      !taskFrames(client, tid, cursor).some(
        (frame) => "type" in frame && frame.type === "task_reload",
      ),
    );
    assert.ok(
      ![...client.tasks.values()].some(
        (task) => task.relationType === "undo-backup",
      ),
    );
  },
);

// Copilot truncates the native history at the selected user message.
harnessTest(
  "undoes a turn before a Copilot compaction",
  { only: ["copilot"], because: "Exercises Copilot native history truncation" },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType);
    const view = await messageListView(client, tid);
    const target = "copilot-compact-undo-target";
    client.sendMessage(tid, `Please reply with "${target}"`);
    const anchor = await waitForUserHistoryAnchor(client, tid, target);
    await expect(lastAssistantText(view, target)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    client.compactTask(tid);
    await expect(view.locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    const preview = await previewUndo(client, tid, anchor);
    await confirmConversationUndo(client, tid, preview);
    await expect(view.locator(boundary)).toHaveCount(0);
    await client.reloadHistory(tid);
    await expect(view.locator(boundary)).toHaveCount(0);
    await expect(assistantText(view, target)).toHaveCount(0);

    client.sendMessage(tid, followUpPrompt);
    await expect(lastAssistantText(view, followUpReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
  },
);

// Claude's live files-only undo stays in flight while its CLI is stopped.
harnessTest(
  "routes approve_retry refusal during native undo only to the sender",
  {
    only: ["claude"],
    because: "Requires Claude's live file checkpoint rewind.",
  },
  async ({ client, agentType, backend }) => {
    const prompts = join(backend.wsDir, ".cydo", "defs", "prompts");
    mkdirSync(prompts, { recursive: true });
    writeFileSync(
      join(prompts, "approve_and_retry.md"),
      "Retry {{tool_name}}",
      {
        flag: "wx",
      },
    );
    const tid = await client.createTask(agentType, "read file README.md");
    const view = await taskView(client, tid);
    await expect(lastAssistantText(view, "Done.")).toBeVisible();
    await client.waitForTurnIdle(tid);

    const marker = "delivery refusal undo checkpoint";
    client.sendMessage(
      tid,
      `edit file README.md replace test with ${marker}`,
    );
    await expect(
      view.locator(".assistant-message", { hasText: "Done." }),
    ).toHaveCount(2);
    await client.waitForTurnIdle(tid);
    // Load the durable checkpoint before opening a preview, which a reload clears.
    await client.reloadHistory(tid);
    const anchor = await waitForUserHistoryAnchor(client, tid, marker);
    await waitForCompactReady(client, tid, true);

    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await peer.reloadHistory(tid);
      const preview = await previewUndo(client, tid, anchor);
      assert.ok("canRevertFiles" in preview && preview.canRevertFiles);
      const claudePid = liveClaudePid(backend.pid);
      const undoStart = client.frames.length;
      process.kill(claudePid, "SIGSTOP");
      try {
        client.undoTask(tid, anchor, false, false, true, preview.scope);
        await waitForCompactReady(client, tid, false);
        const peerStart = peer.frames.length;
        const reason = "Native undo is in progress";
        await client.waitFor("native undo delivery refusal", () => {
          const refusals = client.tasks.get(tid)?.actionRefusals;
          return refusals?.approve_retry === reason && refusals.send === reason;
        });

        const error = client.expectServerError(tid, reason);
        client["send"]({
          type: "approve_retry",
          tid,
          content: { tool_name: "Bash", input: { command: "pwd" } },
        });
        await error;

        // The replay terminator fences earlier deliveries on the peer socket.
        await peer.reloadHistory(tid);
        const peerOutcomes = taskFrames(peer, tid, peerStart).filter(
          (frame) =>
            "type" in frame &&
            frame.type === "error",
        );
        assert.deepEqual(peerOutcomes, []);
        peer.assertHealthy();
      } finally {
        process.kill(claudePid, "SIGCONT");
      }
      await client.waitForOne("files-only undo result", () =>
        taskFrames(client, tid, undoStart).filter(
          (frame) => "type" in frame && frame.type === "undo_result",
        ),
      );
    } finally {
      peer.close();
    }
  },
);
