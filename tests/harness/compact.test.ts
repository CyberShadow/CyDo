import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { writeTestConfig } from "../lib/config";
import { lookupTaskSession, queryLiveBackendDb } from "../lib/history";
import { harnessTest } from "../lib/harness";
import { assistantText, lastAssistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import {
  assertStaleUndoRefused,
  confirmConversationUndo,
  previewUndo,
  taskFrames,
  waitForUserHistoryAnchor,
} from "./history-actions";

const boundary = ".compact-boundary-message";
const initialReply = "before-manual-compact";
const followUpReply = "after-manual-compact";
const piRetainedReply = "retained-pi-context";
const notReady =
  "Context can only be compacted while the agent is running and idle";
const followUpPrompt = `Please reply with "${followUpReply}"`;

function waitForCompactReady(
  client: HarnessClient,
  tid: number,
  ready: boolean,
) {
  return client.waitFor(
    `task ${tid} publishes compact readiness ${ready}`,
    () => {
      const compact = client.tasks.get(tid)?.historyOperations?.compact;
      return compact && Boolean(compact.ready) === ready ? compact : undefined;
    },
  );
}

function shortenPiCompactionWindow() {
  const agentDir = process.env.PI_CODING_AGENT_DIR;
  assert.ok(agentDir, "PI_CODING_AGENT_DIR is required");
  const path = join(agentDir, "settings.json");
  const settings = JSON.parse(readFileSync(path, "utf8"));
  writeFileSync(
    path,
    JSON.stringify({ ...settings, compaction: { keepRecentTokens: 12 } }),
  );
}

async function addPiCompactionHistory(client: HarnessClient, tid: number) {
  // A second turn leaves Pi an earlier complete turn to summarize.
  client.sendMessage(tid, `Please reply with "${piRetainedReply}"`);
  await expect(
    lastAssistantText(taskView(client, tid), piRetainedReply),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
}

async function startIdleTask(
  client: HarnessClient,
  agentType: string,
  withCompactionHistory = false,
) {
  if (withCompactionHistory && agentType === "pi") shortenPiCompactionWindow();
  const tid = await client.createTask(
    agentType,
    `Please reply with "${initialReply}"`,
  );
  await expect(
    lastAssistantText(taskView(client, tid), initialReply),
  ).toBeVisible();
  await client.waitForTurnIdle(tid);
  if (withCompactionHistory && agentType === "pi")
    await addPiCompactionHistory(client, tid);
  return tid;
}

// Claude supports files-only undo through its live checkpoint rewind.
harnessTest(
  "publishes compact readiness around live files-only undo",
  {
    only: ["claude"],
    because: "Claude supports native file checkpoint rewind",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "read file README.md");
    const view = taskView(client, tid);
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
  await expect(taskView(client, tid).locator(boundary)).toHaveCount(0);
}

// Copilot and Antigravity have no manual compaction capability.
harnessTest(
  "compacts an idle task and accepts a follow-up",
  {
    except: ["copilot", "agy"],
    because: "Manual compaction supports Claude, Codex, and Pi",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType, true);
    const view = taskView(client, tid);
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
      const replayBoundaries = replay.messages.filter(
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
    assert.deepEqual(taskErrors(client, tid, cursor), []);
  },
);

// The live driver determines the compaction mechanism and instruction support.
harnessTest(
  "compacts with the live driver after config reload",
  {
    except: ["copilot", "agy"],
    because: "Claude, Codex, and Pi have distinct manual compaction mechanisms",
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
        copilot: undefined,
        agy: undefined,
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
    await expect(taskView(client, tid).locator(boundary)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    assert.deepEqual(taskErrors(client, tid, requestCursor), []);
  },
);

const configuredCompactAgent = "compact-reload-agent";
const taskModeReminder = "Post-compaction task mode reminder";

for (const {
  driver,
  title,
  because,
  reloadedAgent,
  mechanism,
  reminderCount,
} of [
  {
    driver: "codex",
    title:
      "restores the live Codex task role after its configured agent is removed",
    because: "Codex embeds task-mode prompts in user messages",
    reloadedAgent: "compact-replacement-agent",
    mechanism: "codex_native",
    reminderCount: 1,
  },
  {
    driver: "pi",
    title:
      "compacts a live Pi task without a role reminder after its configured agent is removed",
    because: "Pi keeps task-mode prompts in its developer prompt",
    reloadedAgent: "compact-replacement-agent",
    mechanism: "pi_native",
    reminderCount: 0,
  },
  {
    driver: "claude",
    title:
      "compacts a live Claude task without a role reminder after its configured driver changes to Codex",
    because: "Claude keeps task-mode prompts in its developer prompt",
    reloadedAgent: configuredCompactAgent,
    mechanism: "claude_command",
    reminderCount: 0,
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
      const view = taskView(client, tid);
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
      if (reminderCount > 0) {
        await client.waitFor(
          "post-compaction role reminder or diagnostic",
          () =>
            client.systemMessages(tid, taskModeReminder).length > 0 ||
            diagnostics().length > 0,
        );
      }
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);
      assert.deepEqual(diagnostics(), []);
      assert.deepEqual(taskErrors(client, tid, cursor), []);
      assert.equal(
        client.systemMessages(tid, taskModeReminder).length,
        reminderCount,
      );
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
      // A one-shot title or suggestion process can exit during the scan.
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
    const capture = process.env.MOCK_ANTHROPIC_CAPTURE;
    assert.ok(capture, "MOCK_ANTHROPIC_CAPTURE is unset");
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
      readFileSync(capture, "utf8")
        .split("\n")
        .slice(0, -1)
        .map((line): CapturedRequest => JSON.parse(line))
        .filter(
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
    await expect(taskView(client, tid).locator(boundary)).toContainText(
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
    const view = taskView(client, tid);
    // Claude's local command echo can stay pending until assistant output.
    await client.waitFor("recovered compact command echo", () =>
      client.tasks
        .get(tid)
        ?.messages.some(
          (message) =>
            message.type === "user" &&
            message.localCommandRecovery?.command === command,
        ),
    );
    await expect(
      view.locator(".user-message:not(.synthetic-message)", {
        hasText: instructions,
      }),
    ).toBeVisible();
    await expect(view.locator(boundary)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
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
    await expect(taskView(client, tid).locator(boundary)).toHaveCount(1);
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);
    assert.deepEqual(taskErrors(client, tid, cursor), []);

    const capture = process.env.MOCK_ANTHROPIC_CAPTURE;
    assert.ok(capture, "MOCK_ANTHROPIC_CAPTURE is required");
    const requests = readFileSync(capture, "utf8")
      .trimEnd()
      .split("\n")
      .map((line): { userText: string | null } => JSON.parse(line));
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

// Claude and Codex expose a compact operation whose readiness changes mid-turn.
harnessTest(
  "rejects compaction while an agent waits for an answer",
  {
    except: ["copilot", "pi", "agy"],
    because: "Manual compaction supports Claude and Codex",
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
    await expect(taskView(client, tid).locator(boundary)).toHaveCount(0);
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
      lastAssistantText(taskView(client, tid), "Released compact-readiness"),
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

// Supported drivers expose the compact operation even after the session ends.
harnessTest(
  "rejects compaction after the task ends",
  {
    except: ["copilot", "agy"],
    because: "Manual compaction supports Claude, Codex, and Pi",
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
    await expectCompactRejected(client, tid, notReady);
    assert.equal(client.tasks.get(tid)?.alive, false);
  },
);

// Copilot and Antigravity publish history operations without manual compaction.
harnessTest(
  "omits and rejects unsupported compaction",
  {
    only: ["copilot", "agy"],
    because: "CyDo does not support manual compaction for Copilot or Antigravity",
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

for (const { title, entryPoint, target, messagesRemovedAfterCompaction } of [
  {
    title: "refuses an Undo scope opened before Codex manual compaction",
    entryPoint: "agentic",
    target: "compact-undo-target",
    messagesRemovedAfterCompaction: 2,
  },
  {
    title: "refuses an Undo scope after the Codex compaction reminder fails",
    entryPoint: "sysprompt_mode_a",
    target: "COMPACT_UNDO_REMINDER_FAILURE_FIXTURE",
    messagesRemovedAfterCompaction: 1,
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
      const view = messageListView(client, tid);
      await expect(lastAssistantText(view, initialReply)).toBeVisible();
      await client.waitForTurnIdle(tid);

      client.sendMessage(tid, `Please reply with "${target}"`);
      const anchor = await waitForUserHistoryAnchor(client, tid, target);
      await expect(lastAssistantText(view, target)).toBeVisible();
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);

      const original = await previewUndo(client, tid, anchor);
      assert.equal(original.kind, "codex_turns");
      assert.equal(original.messagesRemoved, 1);

      const cursor = client.frames.length;
      client.compactTask(tid);
      await expect(view.locator(boundary)).toHaveCount(1);
      if (entryPoint === "sysprompt_mode_a") {
        await client.waitFor("terminal task-mode reminder failure", () =>
          taskFrames(client, tid, cursor).some(
            (frame) =>
              "event" in frame &&
              frame.event.type === "turn/result" &&
              frame.event.is_error &&
              frame.event.result?.includes("COMPACT_UNDO_REMINDER_REFUSED"),
          ),
        );
      }
      await client.waitForTurnIdle(tid);
      await waitForCompactReady(client, tid, true);

      await assertStaleUndoRefused(client, tid, original);
      await expect(lastAssistantText(view, target)).toBeVisible();
      await expect(view.locator(boundary)).toHaveCount(1);

      const fresh = await previewUndo(client, tid, anchor);
      assert.equal(fresh.kind, original.kind);
      // A delivered reminder occupies its own turn after manual compaction.
      assert.equal(fresh.messagesRemoved, messagesRemovedAfterCompaction);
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

// Codex and Pi queue prompts behind native compaction.
harnessTest(
  "delivers a message submitted alongside native compaction",
  {
    only: ["codex", "pi"],
    because: "Codex and Pi queue prompts during native compaction",
  },
  async ({ client, agentType }) => {
    const tid = await startIdleTask(client, agentType, true);
    await waitForCompactReady(client, tid, true);

    client.compactTask(tid);
    client.sendMessage(tid, followUpPrompt);

    const view = taskView(client, tid);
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
    assert.ok(
      !task.messages.some(
        (message) => message.diagnostic?.subject === "Failed to submit message",
      ) &&
        ![...task.blocks.values()].some(
          (block) =>
            block.type === "diagnostic" &&
            block.subject === "Failed to submit message",
        ),
    );
  },
);

// Codex restores the task role in a turn before draining queued user input.
harnessTest(
  "completes the Codex task-mode reminder before a queued user turn",
  {
    only: ["codex"],
    because: "Codex restores task-mode prompts after compaction",
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      `Please reply with "${initialReply}"`,
      "sysprompt_mode_a",
    );
    const view = taskView(client, tid);
    await expect(lastAssistantText(view, initialReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    const cursor = client.frames.length;
    client.compactTask(tid);
    client.sendMessage(tid, followUpPrompt);

    await expect(lastAssistantText(view, followUpReply)).toHaveText(
      followUpReply,
    );
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    const task = client.tasks.get(tid)!;
    const messages = task.messages;
    const compactIndex = messages.findIndex(
      (message) => message.type === "compact_boundary",
    );
    assert.ok(compactIndex >= 0, "expected a compaction boundary");
    const compactResultIndex = messages.findIndex(
      (message, index) => index > compactIndex && message.type === "result",
    );
    assert.ok(
      compactResultIndex > compactIndex,
      "expected compaction to finish",
    );
    assert.equal(messages[compactResultIndex]?.resultData?.isError, false);

    const reminders = client.systemMessages(task, taskModeReminder);
    assert.equal(reminders.length, 1);
    const reminderIndex = messages.indexOf(reminders[0]!);
    assert.ok(
      reminderIndex > compactResultIndex,
      "reminder follows compaction",
    );
    const reminderResultIndex = messages.findIndex(
      (message, index) => index > reminderIndex && message.type === "result",
    );
    assert.ok(
      reminderResultIndex > reminderIndex,
      "expected a reminder result",
    );
    assert.equal(messages[reminderResultIndex]?.resultData?.isError, false);

    const userIndex = messages.findIndex(
      (message) =>
        message.type === "user" &&
        !message.pending &&
        canonicalUserTextFromDisplayMessage(message) === followUpPrompt,
    );
    assert.ok(
      userIndex > reminderResultIndex,
      "confirmed user submission follows the reminder's completed turn",
    );
    const userResult = messages
      .slice(userIndex + 1)
      .find((message) => message.type === "result");
    assert.equal(userResult?.resultData?.isError, false);
    assert.equal(userResult?.resultData?.result, followUpReply);
    assert.deepEqual(taskErrors(client, tid, cursor), []);
  },
);

// Codex restores a task system prompt with a reminder after compaction.
harnessTest(
  "delivers the Codex task-mode reminder after compaction",
  { only: ["codex"], because: "Codex has no developer prompt support" },
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      `Please reply with "${initialReply}"`,
      "sysprompt_mode_a",
    );
    const view = taskView(client, tid);
    await expect(lastAssistantText(view, initialReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    client.compactTask(tid);
    await expect(view.locator(boundary)).toBeVisible();
    await expect(
      view.locator(".result-divider.system-user-message", {
        hasText: "Post-compaction task mode reminder",
      }),
    ).toBeVisible();
    await client.waitFor(
      "successful turn result after the task-mode reminder",
      () => {
        const task = client.tasks.get(tid)!;
        const compactIndex = task.messages.findIndex(
          (message) => message.type === "compact_boundary",
        );
        const [reminder] = client.systemMessages(
          task,
          "Post-compaction task mode reminder",
        );
        assert.ok(reminder && compactIndex >= 0);
        const reminderIndex = task.messages.indexOf(reminder);
        assert.ok(reminderIndex > compactIndex);
        return task.messages
          .slice(reminderIndex + 1)
          .some(
            (message) =>
              message.type === "result" && !message.resultData?.isError,
          );
      },
    );
    await client.waitForTurnIdle(tid);
  },
);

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
    const view = taskView(client, tid);
    const reminder = "Post-compaction task mode reminder";
    await expect(lastAssistantText(view, initialReply)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

    client.compactTask(tid);
    await expect(view.locator(boundary)).toHaveCount(1);
    await client.waitFor(
      "first Compact delivers the task-mode reminder",
      () => client.systemMessages(tid, reminder).length === 1,
    );
    await client.waitForTurnIdle(tid);
    await waitForCompactReady(client, tid, true);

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

    const compactedTask = client.tasks.get(tid)!;
    const reminders = client.systemMessages(compactedTask, reminder);
    assert.equal(
      reminders.length,
      2,
      "second Compact adds one task-mode reminder",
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

// Each supported driver sends a provider request for its compaction summary.
harnessTest(
  "preserves the task report when manual compaction fails",
  {
    except: ["copilot", "agy"],
    because: "Claude, Codex, and Pi send compaction summary requests",
  },
  async ({ client, agentType, backend }) => {
    if (agentType === "pi") shortenPiCompactionWindow();
    const marker = "COMPACT_FAILURE_FIXTURE";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${initialReply}". ${marker}`,
    );
    await expect(
      lastAssistantText(taskView(client, tid), initialReply),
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
    if (agentType === "pi") {
      const failed = taskFrames(client, tid, cursor).find(
        (frame) => "event" in frame && frame.event.type === "turn/result",
      );
      assert.ok(
        failed && "event" in failed && failed.event.type === "turn/result",
      );
      assert.match(
        failed.event.errors?.join("\n") ?? "",
        /COMPACT_PROBE_REFUSED/,
      );
      await expect(taskView(client, tid).locator(boundary)).toHaveCount(0);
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
    const view = taskView(client, tid);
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
        const reason =
          "Native undo is in progress and this message was not sent";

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
            (frame.type === "error" ||
              frame.type === "cydo/submission_rejected"),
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
