import assert from "node:assert/strict";
import { readFile, readdir, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { harnessTest } from "../lib/harness";

const interactiveWaitSentence =
  "Avoid performing blocking sleep or wait calls longer than 60 seconds, as they may prevent you from communicating with the user for their duration.";

async function recordedBaseInstructions(codexHome: string, sessionId: string) {
  const entries = await readdir(join(codexHome, "sessions"), {
    recursive: true,
    withFileTypes: true,
  });
  const rollouts = entries.filter(
    (entry) =>
      entry.isFile() &&
      entry.name.startsWith("rollout-") &&
      entry.name.endsWith(`-${sessionId}.jsonl`)
  );
  const [rollout] = rollouts;
  assert.ok(
    rollouts.length === 1 && rollout,
    `expected a rollout for ${sessionId}`
  );
  const history = await readFile(
    join(rollout.parentPath, rollout.name),
    "utf8"
  );
  const metadata = JSON.parse(history.slice(0, history.indexOf("\n")));
  assert.equal(metadata.type, "session_meta");
  assert.equal(metadata.payload.id, sessionId);
  const instructions: unknown = metadata.payload.base_instructions?.text;
  assert.equal(
    typeof instructions,
    "string",
    `base instructions for ${sessionId}`
  );
  return instructions as string;
}

// Checks the base instructions Codex records for agentic and user-facing threads.
harnessTest(
  "records agentic wait guidance only in the subtask rollout",
  {
    only: ["codex"],
    because:
      "Checks the base instructions Codex records for agentic and user-facing threads",
  },
  async ({ client, agentType }) => {
    const { CODEX_HOME: codexHome, CYDO_BIN: cydoBin } = process.env;
    assert.ok(codexHome, "the harness must share the backend's CODEX_HOME");
    assert.ok(cydoBin, "the harness must expose its packaged backend");
    const configPath = join(codexHome, "config.toml");
    const config = await readFile(configPath, "utf8");
    assert.match(config, /^model = ".*"$/m);
    await writeFile(
      configPath,
      config.replace(/^model = ".*"$/m, 'model = "gpt-6.2-sol"')
    );

    const parent = await client.createTask(
      agentType,
      'call task research reply with "agentic-waits-child-done"'
    );
    const parentSession = await client.waitFor(
      "conversation session",
      () => client.tasks.get(parent)?.sessionInfo ?? undefined
    );
    const child = await client.waitFor(
      "agentic child",
      () => client.childTids(parent, "subtask")[0]
    );
    const childSession = await client.waitFor(
      "subtask session",
      () => client.tasks.get(child)?.sessionInfo ?? undefined
    );
    await client.waitFor(
      "completed subtask",
      () => client.tasks.get(child)?.status === "completed"
    );
    await client.waitForTurnIdle(parent);

    const guidance = (
      await readFile(
        join(
          dirname(cydoBin),
          "../share/cydo/defs/prompts/codex_agentic_waits.md"
        ),
        "utf8"
      )
    ).trim();
    assert.ok(guidance.length > 0);
    const parentText = await recordedBaseInstructions(
      codexHome,
      parentSession.sessionId
    );
    const childText = await recordedBaseInstructions(
      codexHome,
      childSession.sessionId
    );
    assert.ok(
      parentText.includes(interactiveWaitSentence),
      "conversation retains the stock wait limit"
    );
    assert.ok(
      !parentText.includes(guidance),
      "conversation omits agentic wait guidance"
    );
    assert.ok(
      childText.includes(guidance),
      "subtask records the shipped wait guidance"
    );
    assert.ok(
      !childText.includes(interactiveWaitSentence),
      "subtask omits the stock wait limit"
    );
  }
);
