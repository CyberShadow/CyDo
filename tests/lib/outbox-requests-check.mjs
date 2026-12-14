import assert from "node:assert/strict";
import { test } from "node:test";
import { requestPromptReader } from "./outbox-requests.ts";

const user = (text) => ({ role: "user", content: text });
const context = { role: "developer", content: "Extra context" };

test("Codex context-only growth still counts a replay", () => {
  const read = requestPromptReader(["first"]);
  assert.deepEqual(read({ input: [user("first")] }), ["first"]);
  assert.deepEqual(read({ input: [user("first"), context] }), ["first"]);
});

test("Codex coalesces new inputs without recounting the replayed prefix", () => {
  const read = requestPromptReader(["first", "second", "third"]);
  assert.deepEqual(read({ input: [user("first")] }), ["first"]);
  assert.deepEqual(
    read({ input: [user("first"), context, user("second"), user("third")] }),
    ["second", "third"],
  );
});
