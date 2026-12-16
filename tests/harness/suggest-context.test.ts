import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import { suggestionTracePath } from "../lib/suggestion-trace";
import { previewUndo, waitForUserHistoryAnchor } from "./history-actions";

// The shared e2e config enables dev mode for shadow traces.

async function traceConversation(
  client: HarnessClient,
  agentType: string,
  dataHome: string,
  replies: readonly string[],
) {
  const prompt = (reply: string) => `Please reply with "${reply}"`;
  const tid = await client.createTask(agentType, prompt(replies[0]!));
  let previous: string | undefined;
  let input = "";
  let directory = "";
  for (const [index, reply] of replies.entries()) {
    if (index > 0) client.sendMessage(tid, prompt(reply));
    const traceId = await client.waitFor(
      `shadow trace for reply ${index + 1}`,
      () => {
        const current = client.tasks.get(tid)?.suggestionTraceId;
        return current && current !== previous ? current : undefined;
      },
    );
    previous = traceId;
    await client.waitForTurnIdle(tid);
    directory = suggestionTracePath(dataHome, traceId);
    input = readFileSync(join(directory, "input.txt"), "utf8");
  }
  const conversation = input.split("\nConversation:\n")[1]!;
  assert.ok(conversation, input);
  return { conversation, directory, tid, traceId: previous };
}

harnessTest(
  "suggestion header reports correct user message count",
  {},
  async ({ client, agentType, backend }) => {
    const { conversation } = await traceConversation(
      client,
      agentType,
      backend.env.XDG_DATA_HOME!,
      ["done"],
    );
    assert.match(
      conversation,
      /^\s*\[Session: [1-9]\d* user messages, 0 tool uses\]/,
    );
  },
);

harnessTest(
  "suggestion history includes the final assistant reply with inline options",
  {},
  async ({ client, agentType, backend }) => {
    const { conversation, directory, tid, traceId } = await traceConversation(
      client,
      agentType,
      backend.env.XDG_DATA_HOME!,
      ["Try <suggestion>run the tests</suggestion>."],
    );
    assert.ok(
      conversation.includes("Final assistant message:\nTry run the tests."),
    );
    assert.doesNotMatch(
      conversation.split("Final assistant message:\n")[1]!,
      /<\/?suggestion>/,
    );
    assert.deepEqual(
      JSON.parse(readFileSync(join(directory, "inline.json"), "utf8")),
      ["run the tests"],
    );
    assert.equal(
      JSON.parse(readFileSync(join(directory, "meta.json"), "utf8")).format,
      2,
    );
    const offset = client.frames.length;
    client.disconnect();
    await client.reconnect();
    await client.waitForHistory();
    assert.ok(
      client.frames.slice(offset).some(
        (frame) => "type" in frame && frame.type === "task_history_resume" && frame.tid === tid,
      ),
    );
    assert.equal(client.tasks.get(tid)?.suggestionTraceId, traceId);
  },
);

harnessTest(
  "multi-turn suggestion context has no spurious [...] markers",
  {},
  async ({ client, agentType, backend }) => {
    const { conversation } = await traceConversation(
      client,
      agentType,
      backend.env.XDG_DATA_HOME!,
      [
        "Try <suggestion>alpha</suggestion> first.",
        "Then try <suggestion>beta</suggestion>.",
        "gamma",
      ],
    );
    assert.match(conversation, /\[Session: 3 user messages, 0 tool uses\]/);
    assert.doesNotMatch(conversation, /(^|\n\n)\[\.\.\.]\s*(\n\n|$)/);
    assert.equal((conversation.match(/^USER:/gm) ?? []).length, 2);
    assert.deepEqual(conversation.match(/^A: .*$/gm), [
      "A: Try alpha first.",
      "A: Then try beta.",
    ]);
    assert.ok(conversation.includes("Final assistant message:\ngamma"));
  },
);

harnessTest(
  "suggestion context truncates by turns",
  {},
  async ({ client, agentType, backend }) => {
    const { conversation } = await traceConversation(
      client,
      agentType,
      backend.env.XDG_DATA_HOME!,
      ["one", "two", "three", "four", "five"],
    );
    assert.match(conversation, /\[Session: 5 user messages,/);
    assert.equal((conversation.match(/^USER:/gm) ?? []).length, 4);
    assert.equal((conversation.match(/^A: /gm) ?? []).length, 3);
    assert.ok(conversation.includes("Final assistant message:\nfive"));
  },
);

// Offline undo requires file-backed history edits and auto-resume, which OpenCode lacks.
harnessTest(
  "a post-undo shadow reaches a client that replays after the wake",
  {
    except: ["codex", "pi", "agy", "opencode"],
    because: "Requires file-backed conversation undo with auto-resume.",
  },
  async ({ client, agentType, backend }) => {
    const retained = "SHADOW_UNDO_RETAINED";
    const reverted = "SHADOW_UNDO_REVERTED";
    const dataHome = backend.env.XDG_DATA_HOME!;
    const { tid, traceId, conversation } = await traceConversation(
      client,
      agentType,
      dataHome,
      [retained, reverted],
    );
    assert.ok(traceId);
    assert.ok(conversation.includes(reverted));
    await endTask(client, tid);
    const anchor = await waitForUserHistoryAnchor(client, tid, reverted);
    const preview = await previewUndo(client, tid, anchor);
    const release = client.holdHistoryReloads(tid);
    try {
      const cursor = client.frames.length;
      const outboundCursor = client.sentFrames.length;
      client.undoTask(tid, preview.anchor, false, true, false, preview.scope);
      await client.waitFor("offline undo reload and wake transition", () => {
        const frames = client.frames.slice(cursor);
        const reload = frames.findIndex(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === tid,
        );
        if (reload === -1) return false;
        // The offline wake transitions the task to active and publishes this
        // snapshot in the same backend callback that requests the shadow.
        return frames
          .slice(reload + 1)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_updated" &&
              frame.task.tid === tid &&
              frame.task.alive &&
              frame.task.status === "active",
          );
      });
      assert.ok(
        !client.sentFrames
          .slice(outboundCursor)
          .some(
            (frame) => frame.type === "request_history" && frame.tid === tid,
          ),
        "history remained unsubscribed through the wake",
      );
    } finally {
      release();
    }

    const postUndoTrace = await client.waitFor(
      "shadow trace after undo replay",
      () => {
        const current = client.tasks.get(tid)?.suggestionTraceId;
        return current && current !== traceId ? current : undefined;
      },
    );
    const input = readFileSync(
      join(suggestionTracePath(dataHome, postUndoTrace), "input.txt"),
      "utf8",
    );
    assert.ok(input.includes(retained), input);
    assert.ok(!input.includes(reverted), input);
  },
);
