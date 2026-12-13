import assert from "node:assert/strict";
import { lstat, readdir, readFile } from "node:fs/promises";
import { join } from "node:path";
import { waitForShadowOutput } from "../lib/suggestion-trace";
import { harnessTest } from "../lib/harness";

// Codex-only: exercises Codex ChatGPT credentials stored in auth.json.
harnessTest(
  "one-shot completions with ChatGPT file auth",
  { only: ["codex"], because: "Uses the Codex auth.json credential store" },
  async ({ client, agentType, backend }) => {
    const title = "File Auth Title";
    const tid = await client.createTask(agentType, `Please reply with "${title}"`);

    await client.waitFor("authenticated conversation reply", () =>
      [...(client.tasks.get(tid)?.blocks.values() ?? [])].some(
        (block) => block.type === "text" && block.text.trim() === title,
      ),
    );

    const outcome = await client.waitFor("generated title or title failure", () => {
      const titleUpdate = client.tasks.get(tid)?.title;
      if (titleUpdate === title) return titleUpdate;
      for (const frame of client.frames) {
        if (
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "process/stderr" &&
          frame.event.text.startsWith("failed to generate title:")
        ) {
          return frame.event.text;
        }
      }
    });
    assert.equal(outcome, title);

    const suggestions = await waitForShadowOutput(client, tid, backend.env.XDG_DATA_HOME!);
    assert.ok(suggestions.includes("run the tests"));

    const codexHome = process.env.CODEX_HOME;
    assert.ok(codexHome, "the harness must share the backend's CODEX_HOME");
    const sessions = join(codexHome, "sessions");
    const rollouts = (await readdir(sessions, { recursive: true, withFileTypes: true })).filter(
      (entry) => entry.isFile() && /^rollout-.*\.jsonl$/.test(entry.name),
    );
    const [rollout] = rollouts;
    assert.ok(rollouts.length === 1 && rollout, "only the task thread should have a rollout");
    const history = await readFile(join(rollout.parentPath, rollout.name), "utf8");
    assert.doesNotMatch(history, /Generate a concise title|\[SUGGESTION MODE:/);
    await assert.rejects(lstat(join(codexHome, "oneshot")), { code: "ENOENT" });
  },
);
