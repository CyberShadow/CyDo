import assert from "node:assert/strict";
import {
  reduceComposer,
  type ServerComposer,
} from "../../web/src/composerModel";
import { HarnessClient } from "../../web/src/headless/client";
import { harnessTest } from "../lib/harness";
import {
  markerCommand,
  waitForSleep,
  waitPrompt,
  waitUntilOptions,
} from "../lib/wait-until";

function resumeFrame(client: HarnessClient, cursor: number) {
  const frames = client.frames.slice(cursor);
  const resumes = frames.filter(
    (frame) => "type" in frame && frame.type === "tasks_resume",
  );
  assert.equal(resumes.length, 1);
  assert.ok(
    !frames.some((frame) => "type" in frame && frame.type === "tasks_list"),
  );
  return resumes[0]!;
}

harnessTest(
  "Catalog resume sends changed tasks, deleted IDs and the focus row",
  {},
  async ({ client, agentType }) => {
    const changed = await client.createTask(agentType);
    const deleted = await client.createTask(agentType);
    const untouched = await client.createTask(agentType);
    const focus = await client.createTask(agentType);
    await client.waitFor("all initial catalog rows", () =>
      [changed, deleted, untouched, focus].every((tid) =>
        client.tasks.has(tid),
      ),
    );
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      const checkpoint = client.catalogCheckpoint!;
      const cursor = client.frames.length;
      client.disconnect();
      await peer.setTaskTitle(changed, "Changed while offline");
      peer.send({ type: "delete_task", tid: deleted });
      await peer.waitFor("task deletion", () => !peer.tasks.has(deleted));

      await client.reconnect({ focus });
      const resume = resumeFrame(client, cursor);
      assert.equal(resume.base_rev, checkpoint.rev);
      assert.equal(resume.catalog_epoch, checkpoint.epoch);
      assert.deepEqual(
        new Set(resume.tasks.map(({ tid }) => tid)),
        new Set([changed, focus]),
      );
      assert.deepEqual(resume.deleted, [deleted]);
      assert.equal(client.tasks.get(changed)?.title, "Changed while offline");
      assert.ok(!client.tasks.has(deleted));
      assert.ok(client.tasks.has(untouched));
    } finally {
      peer.close();
    }
  },
);

harnessTest(
  "Catalog resume precedes focus history and restores an unchanged stashed transcript",
  {},
  async ({ client, agentType }) => {
    const stashed = await client.createTask(
      agentType,
      'reply with "Stashed catalog transcript"',
    );
    const peer = new HarnessClient();
    let focused: number;
    try {
      await peer.waitForTaskList();
      focused = await peer.createTask(
        agentType,
        'reply with "Focused catalog transcript"',
      );
      await peer.waitForTurnIdle(focused, (task) =>
        task.messages.some((message) => message.type === "result"),
      );
    } finally {
      peer.close();
    }
    await client.waitForTurnIdle(stashed, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    await client.reloadHistory(stashed);
    assert.ok(client.tasks.get(stashed)?.historyCheckpoint);
    assert.ok(client.tasks.get(focused));
    const cursor = client.frames.length;
    client.disconnect();

    await client.reconnect({ focus: focused, focusHistory: true });
    const resume = resumeFrame(client, cursor);
    assert.deepEqual(
      resume.tasks.map(({ tid }) => tid),
      [focused],
    );
    assert.equal(resume.history_tid, focused);
    await client.waitForHistory();

    const frames = client.frames.slice(cursor);
    assert.ok(
      frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "task_history_start" &&
          frame.tid === focused,
      ) > frames.indexOf(resume),
    );
    assert.ok(
      frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "task_history_resume" &&
          frame.tid === stashed,
      ) > frames.indexOf(resume),
    );
    assert.ok(client.tasks.get(stashed)?.historyLoaded);
    assert.ok(client.tasks.get(focused)?.historyLoaded);
  },
);

harnessTest(
  "Catalog reconnect uses a full list after restarting the server",
  {},
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType);
    await client.setTaskTitle(tid, "Persists through restart");
    const start = client.frames.length;
    client.disconnect();
    await client.reconnect();
    resumeFrame(client, start);

    const previousEpoch = client.catalogCheckpoint!.epoch;
    const cursor = client.frames.length;
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    const frames = client.frames.slice(cursor);
    assert.notEqual(client.catalogCheckpoint?.epoch, previousEpoch);
    assert.ok(
      frames.some(
        (frame) =>
          "type" in frame && frame.type === "tasks_list" && frame.complete,
      ),
    );
    assert.ok(
      !frames.some((frame) => "type" in frame && frame.type === "tasks_resume"),
    );
    assert.equal(client.tasks.get(tid)?.title, "Persists through restart");
  },
);

harnessTest(
  "Catalog reconnect preserves a peer's replacement draft",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType);
    const focus = await client.createTask(agentType);
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await client.waitFor("draft task", () => client.tasks.has(tid));
      client.saveDraft(tid, "Original saved draft");
      await client.waitFor(
        "saved draft",
        () => client.tasks.get(tid)?.serverDraft === "Original saved draft",
      );

      const snapshot = (): ServerComposer => {
        const task = client.tasks.get(tid)!;
        return {
          rev: task.draftRev,
          text: task.serverDraft ?? "",
          outboxIds: task.outbox.map(({ id }) => id),
          imageIds: task.serverDraftImages.images.map(({ id }) => id),
        };
      };
      const base = snapshot();
      const cut = client.frames.length;
      await peer.waitFor(
        "peer has the original draft",
        () => peer.tasks.get(tid)?.draftRev === base.rev,
      );
      client.disconnect();
      peer.saveDraft(tid, "Replacement saved draft");
      await peer.waitFor(
        "peer replacement saved",
        () => peer.tasks.get(tid)?.serverDraft === "Replacement saved draft",
      );

      await client.reconnect({ focus });
      assert.ok(resumeFrame(client, cut).tasks.some((row) => row.tid === tid));
      const recovered = reduceComposer(
        { tid, base, local: base.text },
        { type: "recover", snapshot: snapshot() },
        crypto.randomUUID(),
        true,
      );
      for (const effect of recovered.effects) {
        assert.equal(effect.type, "write");
        client.send(effect.request);
        await peer.waitFor(
          "recovery write arrives",
          () => peer.tasks.get(tid)!.draftRev > base.rev + 1,
        );
      }
      assert.equal(recovered.model.local, "Replacement saved draft");
      assert.deepEqual(recovered.effects, []);
      assert.equal(peer.tasks.get(tid)?.serverDraft, "Replacement saved draft");
      assert.equal(peer.tasks.get(tid)?.draftRev, base.rev + 1);
    } finally {
      peer.close();
    }
  },
);

harnessTest(
  "Catalog reconnect replaces action refusals changed by pause and unpause",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    // A draft cannot be paused; a sleeping task can, without a live process.
    const target = await client.createTask(
      agentType,
      waitPrompt(markerCommand(`${backend.wsDir}/never-ready`), 60),
    );
    await waitForSleep(client, target);
    const drafts = [
      await client.createTask(agentType),
      await client.createTask(agentType),
    ];
    const peer = new HarnessClient();
    try {
      await peer.waitForTaskList();
      await client.waitFor("draft rows", () =>
        drafts.every((tid) => client.tasks.has(tid)),
      );
      const refusals = (from: HarnessClient, tid: number) =>
        from.tasks.get(tid)!.actionRefusals!;
      const admitted = refusals(client, target);
      assert.notEqual(admitted.send, "Task is paused");
      const untouched = drafts.map((tid) => refusals(client, tid));

      const setPaused = async (paused: boolean) => {
        peer.send({ type: paused ? "pause" : "unpause", tid: target });
        await peer.waitFor(
          paused ? "peer sees the pause" : "peer sees the unpause",
          () =>
            peer.tasks.get(target)!.paused === paused &&
            (refusals(peer, target).send === "Task is paused") === paused,
        );
      };
      const assertDraftsKept = () =>
        assert.deepEqual(
          drafts.map((tid) => refusals(client, tid)),
          untouched,
        );
      const resumeChangedRow = async () => {
        const cursor = client.frames.length;
        await client.reconnect();
        const resume = resumeFrame(client, cursor);
        assert.deepEqual(
          resume.tasks.map(({ tid }) => tid),
          [target],
        );
        assert.deepEqual(
          resume.tasks[0]!.action_refusals,
          refusals(peer, target),
        );
        assert.deepEqual(refusals(client, target), refusals(peer, target));
        assertDraftsKept();
      };

      for (const catalogResume of [true, false]) {
        client.disconnect();
        await setPaused(true);
        await resumeChangedRow();
        assert.equal(refusals(client, target).send, "Task is paused");

        client.disconnect();
        await setPaused(false);
        if (catalogResume) {
          await resumeChangedRow();
        } else {
          const cursor = client.frames.length;
          await client.reconnect({ catalogResume });
          const frames = client.frames.slice(cursor);
          assert.ok(
            frames.some(
              (frame) =>
                "type" in frame &&
                frame.type === "tasks_list" &&
                frame.complete,
            ),
          );
          assert.ok(
            !frames.some(
              (frame) => "type" in frame && frame.type === "tasks_resume",
            ),
          );
          assert.deepEqual(refusals(client, target), refusals(peer, target));
          assertDraftsKept();
        }
        assert.deepEqual(refusals(client, target), admitted);
      }
    } finally {
      peer.close();
    }
  },
);
