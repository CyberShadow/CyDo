import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  matchAuxiliaryPattern,
  matchCopilotSubagent,
  matchPattern,
} from "../tests/mock-api/patterns.mjs";

const datetime = "<current_datetime>2026-12-20T12:00:00Z</current_datetime>\n\n";
const childPrompt = 'reply with "Generate a concise title"';
const titlePrompt = readFileSync(
  new URL("../defs/prompts/generate-title.md", import.meta.url),
  "utf8",
).trimEnd().replace("{{user_message}}", 'reply with "Fixture Title"');
const titleIntent = { type: "text", text: "Fixture Title" };

test("spawn child preserves a quoted title instruction in the child prompt", () => {
  assert.deepEqual(matchPattern(`spawn child ${childPrompt}`), {
    type: "spawn_child",
    message: childPrompt,
  });
});

test("Copilot subagent prompts containing title text reach the task matcher", () => {
  const request = `${datetime}copilot subagent sync explore: ${childPrompt}`;
  assert.equal(matchAuxiliaryPattern(request), undefined);
  assert.deepEqual(matchCopilotSubagent(request), {
    type: "builtin_tool",
    name: "task",
    input: {
      name: "explore",
      description: "explore",
      prompt: childPrompt,
      agent_type: "explore",
      mode: "sync",
    },
  });
});

test("standalone title prompt matches after a Copilot datetime prefix", () => {
  assert.deepEqual(matchAuxiliaryPattern(datetime + titlePrompt), titleIntent);
});

test("the OpenCode first-message wrapper preserves title matching", () => {
  const request = `Here is the first message of the conversation:\n\n<message>\n${titlePrompt}\n</message>\n\nReply with only the title.`;
  assert.deepEqual(matchAuxiliaryPattern(request), titleIntent);
});

test("native OpenCode title requests bypass the conversation's tool fixture", () => {
  const request = "Here is the first message of the conversation:\n\n<message>\ncall switchmode plan title-switch-overlap-fixture\n</message>\n\nReply with only the title.";
  assert.deepEqual(matchPattern(request), { type: "text", text: "Test Task" });
});

test("a wrapped CyDo title keeps the title overlap fixture", () => {
  const request = `Here is the first message of the conversation:\n\n<message>\n${titlePrompt} title-switch-overlap-fixture\n</message>\n\nReply with only the title.`;
  assert.deepEqual(matchPattern(request), { type: "held_title", text: "Overlapping Title Survived" });
});
