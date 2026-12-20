import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest, sealTaskMessage } from "../lib/harness";
import { endTask, sendFromComposer } from "../lib/session-lifecycle";
import { confirmConversationUndo, previewUndo } from "./history-actions";

const agent = "opencode";
const nativeHistory = {
  only: [agent] as [typeof agent],
  because: "Exercises OpenCode's native fork and committed revert.",
};
const first = 'reply with "OpenCode first reply"';
const second = 'reply with "OpenCode second reply"';
const next = 'reply with "OpenCode continuation"';

function conversation(client: HarnessClient, tid: number) {
  const task = client.tasks.get(tid)!;
  return task.messages.flatMap((message) => {
    if (message.type === "user" && !message.isMeta && !message.isSynthetic) {
      return [["user", canonicalUserTextFromDisplayMessage(message)]];
    }
    if (message.type === "assistant") {
      const text = (message.blockIds ?? [])
        .flatMap((id) => {
          const block = task.blocks.get(id);
          return block?.type === "text" ? [block.text] : [];
        })
        .join("");
      if (text) return [["assistant", text]];
    }
    return [];
  });
}

function waitForReply(client: HarnessClient, tid: number, text: string) {
  return client.waitForTurnIdle(tid, () =>
    conversation(client, tid).some(
      ([role, content]) => role === "assistant" && content === text,
    ),
  );
}

async function twoTurns(client: HarnessClient) {
  const tid = await client.createTask(agent, first, "blank");
  await waitForReply(client, tid, "OpenCode first reply");
  const prefix = conversation(client, tid);
  client.sendMessage(tid, second);
  await waitForReply(client, tid, "OpenCode second reply");
  return { tid, prefix, full: conversation(client, tid) };
}

function anchorFor(
  client: HarnessClient,
  tid: number,
  kind: "first_user" | "user" | "agent_turn",
  which = kind === "user" ? 1 : 0,
) {
  const eventKind = kind === "first_user" ? "user" : kind;
  return client.waitFor(`${kind} boundary ${which + 1} on task ${tid}`, () => {
    const boundaries = [
      ...client.tasks.get(tid)!.replacementEvents.values(),
    ].flatMap((event) =>
      (event.type === "item/started" || event.type === "turn/stop") &&
      event.history_boundary?.kind === eventKind
        ? [event.history_boundary.anchor]
        : [],
    );
    return boundaries[which];
  });
}

async function fork(client: HarnessClient, tid: number, anchor: string) {
  const existing = new Set(client.childTids(tid, "fork"));
  client.forkTask(tid, anchor);
  const forkTid = await client.waitForOne("fork task", () =>
    client.childTids(tid, "fork").filter((child) => !existing.has(child)),
  );
  await client.reloadHistory(forkTid);
  return forkTid;
}

async function backup(client: HarnessClient, tid: number) {
  const backupTid = await client.waitForOne("pre-undo task", () =>
    client.childTids(tid, "undo-backup"),
  );
  await client.reloadHistory(backupTid);
  const title = client.tasks.get(backupTid)!.title;
  assert(title, "Expected the pre-undo backup to have a title");
  assert.match(title, /\(pre-undo\)$/);
  return backupTid;
}

function waitForNativeUndo(
  client: HarnessClient,
  tid: number,
  kind: "first_user" | "user" | "agent_turn",
) {
  return client.waitFor(
    `native undo at ${kind} on task ${tid}`,
    () =>
      client.tasks.get(tid)?.historyOperations?.undo[kind] ===
      "opencode_native",
  );
}

function waitForStopped(client: HarnessClient, tid: number) {
  return client.waitFor("source stopped and history operation released", () => {
    const task = client.tasks.get(tid)!;
    return !task.alive && task.inputState === "stopped";
  });
}

function initGit(directory: string) {
  execFileSync("git", ["init", "-q", directory]);
}

function providerMessages(client: HarnessClient, prompt: string) {
  const capture = process.env.MOCK_ANTHROPIC_CAPTURE;
  assert.ok(capture, "MOCK_ANTHROPIC_CAPTURE is required");
  return client.waitFor("provider request from the fork", () => {
    if (!existsSync(capture)) return;
    const request = readFileSync(capture, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map(
        (
          line,
        ): { userText: string | null; tools: unknown[]; messages: unknown[] } =>
          JSON.parse(line),
      )
      .find(
        ({ userText, tools }) => tools.length && userText?.includes(prompt),
      );
    if (request) return JSON.stringify(request.messages);
  });
}

// OpenCode only: a native fork seeds the cut prompt and delivers an inbox notice.
harnessTest(
  "forks before the second prompt and continues",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    const sessionId = client.tasks.get(tid)!.sessionInfo?.sessionId;
    const forkTid = await fork(
      client,
      tid,
      await anchorFor(client, tid, "user"),
    );
    assert.deepEqual(conversation(client, forkTid), prefix);
    assert.equal(client.tasks.get(forkTid)!.serverDraft, second);
    await sendFromComposer(client, forkTid, next);
    await waitForReply(client, forkTid, "OpenCode continuation");

    const request = await providerMessages(client, next);
    const markers = [
      JSON.stringify(first).slice(1, -1),
      'OpenCode first reply"',
      "<fork-notice>",
      "</fork-notice>",
      JSON.stringify(next).slice(1, -1),
    ];
    let previous = -1;
    for (const marker of markers) {
      const current = request.indexOf(marker, previous + 1);
      assert.ok(current > previous, `Missing or out-of-order marker: ${marker}`);
      previous = current;
    }
    assert.doesNotMatch(request, /OpenCode second reply/);
    const notices = client.tasks
      .get(forkTid)!
      .messages.filter(
        (message) =>
          message.type === "user" &&
          message.isSynthetic &&
          canonicalUserTextFromDisplayMessage(message).includes(
            "<fork-notice>",
          ),
      );
    assert.equal(notices.length, 1);
    assert.deepEqual(conversation(client, tid), full);
    assert.equal(client.tasks.get(tid)!.alive, true);
    assert.equal(client.tasks.get(tid)!.sessionInfo?.sessionId, sessionId);
  },
);

// OpenCode only: the native fork at the first user boundary has an empty transcript.
harnessTest(
  "forks before the first prompt",
  nativeHistory,
  async ({ client }) => {
    const tid = await client.createTask(agent, first, "blank");
    await waitForReply(client, tid, "OpenCode first reply");
    const forkTid = await fork(
      client,
      tid,
      await anchorFor(client, tid, "first_user"),
    );
    assert.deepEqual(conversation(client, forkTid), []);
    assert.equal(client.tasks.get(forkTid)!.serverDraft, first);
    await sendFromComposer(client, forkTid, first);
    await waitForReply(client, forkTid, "OpenCode first reply");
  },
);

// OpenCode only: native turn boundaries include the selected assistant execution.
harnessTest(
  "forks through an earlier turn and through the tip",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    const earlier = await fork(
      client,
      tid,
      await anchorFor(client, tid, "agent_turn"),
    );
    const tip = await fork(
      client,
      tid,
      await anchorFor(client, tid, "agent_turn", 1),
    );
    assert.deepEqual(conversation(client, earlier), prefix);
    assert.deepEqual(conversation(client, tip), full);
  },
);

// OpenCode only: forks a stopped task through its passive native server.
harnessTest("forks a stopped task", nativeHistory, async ({ client }) => {
  const { tid, prefix, full } = await twoTurns(client);
  await endTask(client, tid);
  const forkTid = await fork(client, tid, await anchorFor(client, tid, "user"));
  await waitForStopped(client, tid);
  assert.deepEqual(conversation(client, forkTid), prefix);
  const empty = await fork(
    client,
    tid,
    await anchorFor(client, tid, "first_user"),
  );
  assert.deepEqual(conversation(client, empty), []);
  assert.equal(client.tasks.get(empty)!.serverDraft, first);
  assert.deepEqual(conversation(client, tid), full);
});

// OpenCode only: commits a live revert, then replays source and backup after a restart.
harnessTest(
  "undoes a live prompt and reloads the cut and backup",
  nativeHistory,
  async ({ client, backend }) => {
    const { tid, prefix, full } = await twoTurns(client);
    const sessionId = client.tasks.get(tid)!.sessionInfo?.sessionId;
    await waitForNativeUndo(client, tid, "user");
    const preview = await previewUndo(
      client,
      tid,
      await anchorFor(client, tid, "user"),
    );
    assert.equal(preview.kind, "history_entries");
    assert.equal(preview.messagesRemoved, 2);
    assert.equal(preview.canRevertFiles, false);
    await confirmConversationUndo(client, tid, preview);
    const backupTid = await backup(client, tid);
    assert.deepEqual(conversation(client, backupTid), full);
    assert.deepEqual(conversation(client, tid), prefix);
    const empty = await fork(
      client,
      tid,
      await anchorFor(client, tid, "first_user"),
    );
    assert.deepEqual(conversation(client, empty), []);
    assert.equal(client.tasks.get(empty)!.serverDraft, first);
    await client.waitFor(
      "cut prompt restored as draft",
      () =>
        client.tasks
          .get(tid)!
          .recoveredDrafts.some(({ text }) => text === second),
    );
    assert.equal(client.tasks.get(tid)!.alive, true);
    assert.equal(client.tasks.get(tid)!.sessionInfo?.sessionId, sessionId);
    client.sendMessage(tid, next);
    await waitForReply(client, tid, "OpenCode continuation");
    const continued = [
      ...prefix,
      ["user", next],
      ["assistant", "OpenCode continuation"],
    ];
    assert.deepEqual(conversation(client, tid), continued);

    client.disconnect();
    await backend.restart();
    await client.reconnect();
    await client.waitForTaskList();
    await client.reloadHistory(tid);
    await client.reloadHistory(backupTid);
    assert.deepEqual(conversation(client, tid), continued);
    assert.deepEqual(conversation(client, backupTid), full);
  },
);

// OpenCode only: resolves an assistant boundary to a native cut after its prompt.
harnessTest(
  "undoes an assistant turn and keeps its prompt",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix } = await twoTurns(client);
    await waitForNativeUndo(client, tid, "agent_turn");
    const preview = await previewUndo(
      client,
      tid,
      await anchorFor(client, tid, "agent_turn", 1),
    );
    assert.equal(preview.retainsPrompt, true);
    assert.equal(preview.messagesRemoved, 1);
    assert.equal(preview.canRevertFiles, false);
    await confirmConversationUndo(client, tid, preview);
    assert.deepEqual(conversation(client, tid), [...prefix, ["user", second]]);
    client.sendMessage(tid, next);
    await waitForReply(client, tid, "OpenCode continuation");
  },
);

for (const revertFiles of [true, false]) {
  // OpenCode only: uses native Git snapshots to preview and optionally revert files.
  harnessTest(
    revertFiles
      ? "undoes a Git turn and its file changes"
      : "undoes a Git turn and keeps its file changes",
    nativeHistory,
    async ({ client, backend }) => {
      initGit(backend.wsDir);
      const file = join(backend.wsDir, "a.txt");
      const tid = await client.createTask(agent, first, "blank");
      await waitForReply(client, tid, "OpenCode first reply");
      const prefix = conversation(client, tid);
      client.sendMessage(tid, "create file a.txt with content snapshot");
      await client.waitFor("a.txt exists", () => existsSync(file));
      await client.waitForTurnIdle(tid);
      await anchorFor(client, tid, "agent_turn", 1);
      await waitForNativeUndo(client, tid, "user");

      const preview = await previewUndo(
        client,
        tid,
        await anchorFor(client, tid, "user"),
      );
      assert.equal(preview.canRevertFiles, true);
      assert.equal(preview.filesRequireConversation, true);
      assert.deepEqual(preview.fileChanges?.files, ["a.txt"]);

      if (revertFiles) {
        const refused = client.expectServerError(
          tid,
          "OpenCode reverts files only together with the conversation",
        );
        client.undoTask(tid, preview.anchor, false, false, true, preview.scope);
        await refused;
        const cursor = client.frames.length;
        client.undoTask(tid, preview.anchor, false, true, true, preview.scope);
        await client.waitFor("conversation reloaded after file revert", () =>
          client.frames
            .slice(cursor)
            .some(
              (frame) =>
                "type" in frame &&
                frame.type === "task_history_end" &&
                frame.tid === tid,
            ),
        );
      } else {
        await confirmConversationUndo(client, tid, preview);
      }
      assert.equal(existsSync(file), !revertFiles);
      assert.deepEqual(conversation(client, tid), prefix);
    },
  );
}

// OpenCode only: holds its real shell tool at the native permission gate.
harnessTest(
  "refuses undo while a root tool waits for permission",
  {
    ...nativeHistory,
    cydoConfig: `default_agent: opencode
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  opencode:
    driver: opencode
`,
  },
  async ({ client }) => {
    const tid = await client.createTask(agent, first, "blank");
    await waitForReply(client, tid, "OpenCode first reply");
    const anchor = await anchorFor(client, tid, "first_user");
    await waitForNativeUndo(client, tid, "first_user");
    const preview = await previewUndo(client, tid, anchor);
    client.sendMessage(tid, "run command echo held");
    const permission = await client.waitFor(
      "shell permission",
      () => client.tasks.get(tid)?.pendingPermission ?? undefined,
    );
    try {
      await client.waitFor("busy root hides fork and undo", () => {
        const operations = client.tasks.get(tid)?.historyOperations;
        return (
          operations &&
          !Object.keys(operations.undo).length &&
          !Object.keys(operations.fork).length
        );
      });
      const refused = client.expectServerError(
        tid,
        "UUID not found in task history",
      );
      client.undoTask(tid, anchor, false, true, false, preview.scope);
      await refused;
      assert.deepEqual(client.childTids(tid, "undo-backup"), []);
    } finally {
      client.send({
        type: "permission_prompt_response",
        tid,
        tool_use_id: permission.toolUseId,
        content: JSON.stringify({ behavior: "deny" }),
      });
    }
  },
);

// OpenCode only: a private owner must close after cutting the final replayed idle.
harnessTest(
  "undoes the second prompt while stopped and resumes",
  nativeHistory,
  async ({ client }) => {
    const { tid, prefix, full } = await twoTurns(client);
    await endTask(client, tid);
    await waitForNativeUndo(client, tid, "user");
    const preview = await previewUndo(
      client,
      tid,
      await anchorFor(client, tid, "user"),
    );
    await confirmConversationUndo(client, tid, preview);
    await waitForStopped(client, tid);
    assert.deepEqual(conversation(client, tid), prefix);
    assert.deepEqual(conversation(client, await backup(client, tid)), full);
    client.resumeTask(tid);
    await client.waitFor(
      "shortened task resumes",
      () => client.tasks.get(tid)?.inputState === "ready",
    );
    client.sendMessage(tid, next);
    await waitForReply(client, tid, "OpenCode continuation");
    assert.deepEqual(conversation(client, tid), [
      ...prefix,
      ["user", next],
      ["assistant", "OpenCode continuation"],
    ]);
  },
);

async function spawnChild(client: HarnessClient) {
  const owner = await client.createTask(
    agent,
    'spawn task reply with "OpenCode child reply"',
    "blank",
  );
  const child = await client.waitForOne("native OpenCode child", () =>
    client.childTids(owner, "native-subagent"),
  );
  await waitForReply(client, child, "OpenCode child reply");
  await waitForReply(client, owner, "parent wake reply");
  await client.waitForHistory();
  await waitForNativeUndo(client, child, "first_user");
  await waitForNativeUndo(client, owner, "first_user");
  return { owner, child };
}

// OpenCode only: an attached native child can fork and continue after an in-place cut.
harnessTest(
  "forks and undoes an idle child and reloads its new turn",
  nativeHistory,
  async ({ client }) => {
    const { owner, child } = await spawnChild(client);
    const ownerBefore = conversation(client, owner);
    const childBefore = conversation(client, child);
    const anchor = await anchorFor(client, child, "first_user");
    const forkTid = await fork(client, child, anchor);
    assert.equal(client.tasks.get(forkTid)!.resourceKind, undefined);
    assert.deepEqual(conversation(client, forkTid), []);
    const preview = await previewUndo(client, child, anchor);
    await confirmConversationUndo(client, child, preview);
    assert.deepEqual(
      conversation(client, await backup(client, child)),
      childBefore,
    );
    assert.deepEqual(conversation(client, child), []);
    assert.deepEqual(conversation(client, owner), ownerBefore);

    sealTaskMessage(client, child, next);
    await waitForReply(client, child, "OpenCode continuation");
    const expected = [
      ["user", next],
      ["assistant", "OpenCode continuation"],
    ];
    assert.deepEqual(conversation(client, child), expected);
    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      const replay = await fresh.reloadHistory(child);
      assert.deepEqual(conversation(fresh, child), expected);
      assert.deepEqual(
        replay.messages.filter((row) => row.type === "diagnostic"),
        [],
      );
      fresh.assertHealthy();
      assert.deepEqual(fresh.unknownAgentData(), []);
    } finally {
      fresh.close();
    }
  },
);

// OpenCode only: publishes undo readiness to open root and native child histories.
harnessTest(
  "updates open histories during a child run and forks the idle root",
  nativeHistory,
  async ({ client, backend }) => {
    const { owner, child } = await spawnChild(client);
    const ownerTip = [
      ...client.tasks.get(owner)!.replacementEvents.values(),
    ].filter(
      (event) =>
        event.type === "turn/stop" &&
        event.history_boundary?.kind === "agent_turn",
    ).length;
    const anchor = await anchorFor(client, owner, "agent_turn", ownerTip - 1);
    const held = blockedCommand(backend.wsDir, "opencode-undo-child-idle");
    sealTaskMessage(client, child, held.prompt);
    try {
      await held.waitForStart(client);
      await client.waitFor(
        "both open histories hide undo while child runs",
        () => {
          const root = client.tasks.get(owner)?.historyOperations;
          const route = client.tasks.get(child)?.historyOperations;
          return (
            root &&
            route &&
            !Object.keys(root.undo).length &&
            !Object.keys(route.undo).length
          );
        },
      );
      assert.equal(
        client.tasks.get(owner)?.historyOperations?.fork.agent_turn,
        "opencode_native",
      );
      const forkTid = await fork(client, owner, anchor);
      assert.deepEqual(client.childTids(forkTid, "native-subagent"), []);
      await expect(
        taskView(client, forkTid).getByText("parent wake reply", {
          exact: true,
        }),
      ).toBeVisible();
    } finally {
      held.release();
    }
    await waitForNativeUndo(client, child, "first_user");
    await waitForNativeUndo(client, owner, "first_user");
  },
);

// OpenCode only: root conversation undo preserves the native child and its separate history.
harnessTest(
  "undoes a parent spawn without undoing the child's history or files",
  nativeHistory,
  async ({ client, backend }) => {
    initGit(backend.wsDir);
    const { owner, child } = await spawnChild(client);
    const childBefore = conversation(client, child);
    const anchor = await anchorFor(client, owner, "first_user");
    const preview = await previewUndo(client, owner, anchor);
    assert.equal(preview.canRevertFiles, false);
    const refused = client.expectServerError(
      owner,
      "This turn started subagents; their changes are not reverted",
    );
    client.undoTask(owner, anchor, false, true, true, preview.scope);
    await refused;
    await confirmConversationUndo(client, owner, preview);
    assert.deepEqual(conversation(client, owner), []);
    assert.deepEqual(client.childTids(owner, "native-subagent"), [child]);
    await client.reloadHistory(child);
    assert.deepEqual(conversation(client, child), childBefore);
  },
);

// OpenCode only: the native fork notice is parked until the first submission.
harnessTest(
  "undoes a stopped fork with a parked fork notice",
  nativeHistory,
  async ({ client }) => {
    const { tid, full } = await twoTurns(client);
    const forkTid = await fork(
      client,
      tid,
      await anchorFor(client, tid, "agent_turn", 1),
    );
    await waitForStopped(client, forkTid);
    assert.deepEqual(conversation(client, forkTid), full);

    const anchor = await anchorFor(client, forkTid, "first_user");
    const preview = await previewUndo(client, forkTid, anchor);
    assert.equal(preview.messagesRemoved, 4);
    await confirmConversationUndo(client, forkTid, preview);

    const backupTid = await backup(client, forkTid);
    assert.deepEqual(client.childTids(forkTid, "undo-backup"), [backupTid]);
    assert.deepEqual(conversation(client, backupTid), full);
    await waitForStopped(client, forkTid);
    assert.deepEqual(conversation(client, forkTid), []);

    client.sendMessage(forkTid, next);
    await waitForReply(client, forkTid, "OpenCode continuation");
    assert.deepEqual(conversation(client, tid), full);
  },
);

const privateUndoWrapper = "/tmp/cydo-test-workspace/opencode-private-undo";
const privateUndoRelay = `
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, writeFileSync } from "node:fs";
import { createServer, request } from "node:http";
import { createInterface } from "node:readline";
const [cli, holdStage, stageHeld, ...args] = process.argv.slice(2);
const worker = spawn(cli, args, { stdio: ["inherit", "pipe", "inherit"] });
process.on("SIGTERM", () => worker.kill("SIGTERM"));
worker.on("exit", (code) => process.exit(code ?? 1));
const [ready] = await once(createInterface({ input: worker.stdout }), "line");
const { url } = JSON.parse(ready);
const server = createServer((incoming, downstream) => {
  if (incoming.method === "POST" && incoming.url.endsWith("/revert/stage") && existsSync(holdStage)) {
    incoming.resume();
    incoming.on("end", () => writeFileSync(stageHeld, String(worker.pid)));
    return;
  }
  const proxy = request(new URL(incoming.url, url), {
    method: incoming.method,
    headers: incoming.headers,
  }, (response) => {
    downstream.writeHead(response.statusCode, response.headers);
    response.pipe(downstream);
  });
  proxy.on("error", (error) => downstream.destroy(error));
  downstream.on("close", () => proxy.destroy());
  incoming.pipe(proxy);
});
server.listen(0, "127.0.0.1");
await once(server, "listening");
console.log(JSON.stringify({ url: "http://127.0.0.1:" + server.address().port }));
`;

function nativeMessageRows(client: HarnessClient, tid: number) {
  const id = client.tasks.get(tid)?.sessionInfo?.sessionId;
  assert.ok(id && /^ses_[a-zA-Z0-9]+$/.test(id));
  const data = process.env.XDG_DATA_HOME;
  assert.ok(data);
  const output = execFileSync(
    "sqlite3",
    [
      "-readonly",
      "-cmd",
      ".timeout 5000",
      "-json",
      join(data, "opencode", "opencode.db"),
      "SELECT id, type, data FROM session_message WHERE session_id='" +
        id +
        "' ORDER BY seq",
    ],
    { encoding: "utf8" },
  );
  return output.trim()
    ? (JSON.parse(output) as { id: string; type: string; data: string }[])
    : [];
}

// OpenCode only: stopped undo opens a native owner without applying pending configuration.
harnessTest(
  "keeps the saved model during successful and rejected stopped undo",
  {
    ...nativeHistory,
    backendEnv: { CYDO_OPENCODE_BIN: privateUndoWrapper },
    cydoConfig: `default_agent: opencode
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  opencode:
    driver: opencode
    model_aliases:
      large: {model: anthropic/claude-opus-4-6, effort: high}
      small: {model: anthropic/claude-sonnet-4-6, effort: low}
`,
  },
  async ({ client, backend }) => {
    const bash = execFileSync("sh", ["-c", "command -v bash"], {
      encoding: "utf8",
    }).trim();
    const cli = execFileSync("sh", ["-c", "command -v opencode"], {
      encoding: "utf8",
    }).trim();
    const relay = join(backend.wsDir, "private-undo-relay.mjs");
    const holdStage = join(backend.wsDir, "private-undo-hold-stage");
    const stageHeld = join(backend.wsDir, "private-undo-stage-held");
    writeFileSync(relay, privateUndoRelay);
    writeFileSync(
      privateUndoWrapper,
      [
        "#!" + bash,
        'if [[ "$1" == serve && "$OPENCODE_CONFIG_CONTENT" == *instructions* ]]; then',
        "exec '" +
          [process.execPath, relay, cli, holdStage, stageHeld].join("' '") +
          "' \"$@\"",
        "fi",
        "exec '" + cli + "' \"$@\"",
      ].join("\n") + "\n",
      { mode: 0o700 },
    );

    for (const rejectStage of [false, true]) {
      const tid = await client.createDraftTask(
        agent,
        "Private undo model",
        "local",
        backend.wsDir,
      );
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class: "small" })).error,
        undefined,
      );
      client.sendMessage(tid, first);
      await waitForReply(client, tid, "OpenCode first reply");
      const prefix = conversation(client, tid);
      client.sendMessage(tid, second);
      await waitForReply(client, tid, "OpenCode second reply");
      const full = conversation(client, tid);
      const original = nativeMessageRows(client, tid);
      assert.match(
        original.find(({ type }) => type === "assistant")!.data,
        /claude-sonnet-4-6/,
      );
      await endTask(client, tid);
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class: "large" })).error,
        undefined,
      );
      const anchor = await anchorFor(client, tid, "user");
      const preview = await previewUndo(client, tid, anchor);
      const cut = original.findIndex(({ id }) => id === anchor);
      assert.ok(cut > 0);

      if (rejectStage) {
        writeFileSync(holdStage, "");
        const refused = client.expectServerError(tid, [
          "Undo failed: OpenCode HTTP request failed: Connection closed",
          "Undo failed: OpenCode HTTP client closed",
        ]);
        client.undoTask(tid, anchor, false, true, false, preview.scope);
        const worker = await client.waitFor(
          "native stage held by the relay",
          () =>
            existsSync(stageHeld)
              ? Number(readFileSync(stageHeld, "utf8"))
              : undefined,
        );
        try {
          assert.deepEqual(nativeMessageRows(client, tid), original);
        } finally {
          process.kill(worker, "SIGKILL");
        }
        await refused;
      } else {
        await confirmConversationUndo(client, tid, preview);
      }

      await waitForStopped(client, tid);
      await client.reloadHistory(tid);
      assert.deepEqual(
        nativeMessageRows(client, tid),
        rejectStage ? original : original.slice(0, cut),
      );
      assert.deepEqual(conversation(client, tid), rejectStage ? full : prefix);
      assert.deepEqual(conversation(client, await backup(client, tid)), full);
    }
  },
);
