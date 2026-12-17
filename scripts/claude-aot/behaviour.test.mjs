import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { join } from "node:path";
import { test } from "node:test";
import { cacheRoot } from "./lib/cache.mjs";
import {
  enumFields,
  idKeys,
  journalRows,
  opaque,
  pairRows,
  pattern,
  project,
  sessionKeys,
  uuid,
  walked,
} from "./projection.mjs";

const runs = join(cacheRoot, "runs");
const captures = [];
let directories;
try {
  directories = await readdir(runs);
} catch (error) {
  if (error.code !== "ENOENT") throw error;
  directories = [];
}
for (const run of directories) {
  for (const label of await readdir(join(runs, run))) {
    const { frames, failure, journalFiles } = JSON.parse(
      await readFile(join(runs, run, label, "capture.json"), "utf8"),
    );
    if (!failure)
      captures.push({
        label: `${run}/${label}`,
        frames,
        journal: journalRows(journalFiles),
      });
  }
}
assert(
  captures.length,
  "no successful captures under <cache>/runs; run behaviour first",
);

function rawRows({ frames, journal }) {
  return [...frames, ...journal];
}

function projectedRows({ stream, journal }) {
  return [...stream, ...journal];
}

function walk(value, path, key, visit) {
  if (!visit(value, path, key) || !value || typeof value !== "object") return;
  if (Array.isArray(value)) {
    value.forEach((item, index) => walk(item, `${path}[${index}]`, key, visit));
  } else {
    for (const [name, child] of Object.entries(value))
      walk(child, path ? `${path}.${name}` : name, name, visit);
  }
}

function isId(value, key) {
  return (
    typeof value === "string" &&
    (sessionKeys.has(key) || (idKeys.has(key) && uuid.test(value)))
  );
}

const encoded = (row) => ({ row, signature: JSON.stringify(row) });

// Keep these expectations independent of the production schema so a
// payload accidentally moved into the walk list still fails the replay.
const payloadBoundaries = {
  assistant: ["message.content[].input"],
  user: ["message.content[].content", "tool_use_result", "toolUseResult"],
  control_request: ["request.input"],
  control_response: ["response.response.updatedInput"],
  "call-started": ["input"],
  "api-request": ["params", "tail"],
  "api-request-blob": ["message"],
  "api-request-shape": ["shape"],
  attachment: [
    "attachment.systemPrompt",
    "attachment.tools",
    "attachment.context",
  ],
  result: ["modelUsage", "model_usage_since_last_result"],
  "cost-state": ["modelUsage"],
};

test("observed containers are classified once and UUID fields are declared", (t) => {
  const versions = new Set();
  const issues = new Set();
  for (const [type, paths] of Object.entries(walked)) {
    for (const path of paths) {
      if (opaque[type]?.includes(path))
        issues.add(`both walked and opaque: ${type} ${path}`);
    }
  }
  for (const cap of captures) {
    for (const { frame } of rawRows(cap)) {
      if (frame.type === "system" && frame.subtype === "init")
        versions.add(frame.claude_code_version);
      walk(frame, "", "", (value, path, key) => {
        const container = pattern(path);
        if (opaque[frame.type]?.includes(container)) return false;
        if (value && typeof value === "object" && path) {
          if (!walked[frame.type]?.includes(container))
            issues.add(`unclassified: ${frame.type} ${container}`);
        } else if (
          typeof value === "string" &&
          uuid.test(value) &&
          !isId(value, key)
        ) {
          issues.add(`undeclared UUID field: ${frame.type} ${container}`);
        }
        return true;
      });
    }
  }
  t.diagnostic(
    `${captures.length} captures, Claude ${[...versions].sort().join(", ")}`,
  );
  assert.deepEqual([...issues].sort(), []);
});

test("projected paths and values contain no payload data", () => {
  const leaks = new Set();
  for (const cap of captures) {
    const projected = project(cap);
    const rows = rawRows(cap);
    assert.deepEqual(projected.unclassified, [], cap.label);
    assert.doesNotMatch(
      JSON.stringify(projected),
      /fixture|test-key-mock|\/tmp|\/home|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/i,
      cap.label,
    );
    for (const [index, row] of projectedRows(projected).entries()) {
      const type = rows[index].frame.type;
      const paths = [
        ...row.keys,
        ...row.values.map((value) => value.slice(0, value.indexOf(": "))),
      ];
      for (const path of paths) {
        const container = pattern(path);
        if (
          payloadBoundaries[type]?.some(
            (payload) =>
              container.startsWith(`${payload}.`) ||
              container.startsWith(`${payload}[`),
          )
        )
          leaks.add(`${type} ${container}`);
      }
    }
  }
  assert.deepEqual([...leaks].sort(), [], "projected paths under payloads");
});

const payloadUuid = "11111111-2222-4333-8444-555555555555";
const freeTextUuid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

function mutate({ direction, frame }) {
  function replace(value, path, key, hidden) {
    hidden ||= payloadBoundaries[frame.type]?.includes(pattern(path));
    if (Array.isArray(value)) {
      const items = value.map((item, index) =>
        replace(item, `${path}[${index}]`, key, hidden),
      );
      if (hidden) items.push(payloadUuid);
      return items;
    }
    if (value && typeof value === "object") {
      const entries = Object.entries(value).map(([name, child]) => [
        name,
        replace(child, path ? `${path}.${name}` : name, name, hidden),
      ]);
      if (hidden) entries.push(["extraKey", { nested: [1, 2] }]);
      return Object.fromEntries(entries);
    }
    if (typeof value !== "string") return value;
    if (hidden) return payloadUuid;
    if (
      idKeys.has(key) ||
      sessionKeys.has(key) ||
      enumFields.has(key) ||
      key === "type" ||
      key === "capabilities"
    )
      return value;
    return freeTextUuid;
  }
  return { direction, frame: replace(frame, "", "", false) };
}

test("UUID-shaped free text and mutated payloads do not change projection", () => {
  for (const cap of captures) {
    assert.deepEqual(
      project({
        frames: cap.frames.map(mutate),
        journal: cap.journal.map(mutate),
      }),
      project(cap),
      cap.label,
    );
  }
});

test("removing a reference row preserves every remaining alias", (t) => {
  let checked = 0;
  for (const cap of captures) {
    const rows = rawRows(cap);
    const full = projectedRows(project(cap));
    const references = [];
    const holders = new Map();
    for (const [index, { frame }] of rows.entries()) {
      const links = [];
      walk(frame, "", "", (value, path, key) => {
        if (opaque[frame.type]?.includes(pattern(path))) return false;
        if (isId(value, key)) {
          links.push({ path, value });
          const indices = holders.get(value) ?? new Set();
          indices.add(index);
          holders.set(value, indices);
        }
        return true;
      });
      references.push(links);
    }
    for (const [index, { direction, frame }] of rows.entries()) {
      if (direction === "stdin" && frame.type === "control_request") continue;
      if (
        references[index].some(
          ({ path, value }) =>
            holders.get(value).size < 3 ||
            full[index].values.includes(`${path}: uuid definition`),
        )
      )
        continue;
      const result = project({
        frames: cap.frames.filter((_, position) => position !== index),
        journal: cap.journal.filter(
          (_, position) => position + cap.frames.length !== index,
        ),
      });
      assert.deepEqual(
        projectedRows(result),
        full.filter((_, position) => position !== index),
        `${cap.label}: removal of ${frame.type} at ${index + 1}`,
      );
      checked++;
    }
  }
  assert(checked > 0);
  t.diagnostic(`${checked} removal and insertion checks`);
});

test("each single insertion yields one change", (t) => {
  let checked = 0;
  for (const cap of captures) {
    const { stream, journal } = project(cap);
    for (const surface of [stream, journal]) {
      const rows = surface.map(encoded);
      for (const [index, added] of rows.entries()) {
        const before = rows.filter((_, position) => position !== index);
        const changes = [...pairRows(before, rows)].filter(
          ([old, newer]) => old?.signature !== newer?.signature,
        );
        assert.deepEqual(
          changes,
          [[undefined, added]],
          `${cap.label}: insertion at ${index + 1}`,
        );
        checked++;
      }
    }
  }
  t.diagnostic(`${checked} single-insertion checks`);
});

test("attachment insertion and modification pair only the matching rows", () => {
  let checked = 0;
  for (const cap of captures.filter(({ label }) => /-plain-\d+$/.test(label))) {
    const rows = project(cap).journal;
    const [environment, model, deferred] = [
      "environment",
      "model",
      "deferred_tools_delta",
    ].map((type) =>
      rows.find(({ values }) => values.includes(`attachment.type: ${type}`)),
    );
    if (!environment || !model || !deferred) continue;
    const before = [model, deferred].map(encoded);
    const [inserted, modified, anchor] = [
      environment,
      { ...model, keys: [...model.keys, "attachment.newKey"].sort() },
      deferred,
    ].map(encoded);
    assert.deepEqual(
      [...pairRows(before, [inserted, modified, anchor])],
      [
        [undefined, inserted],
        [before[0], modified],
        [before[1], anchor],
      ],
      cap.label,
    );
    checked++;
  }
  assert(
    checked > 0,
    "capture a plain journal with environment, model and deferred tool attachments",
  );
});

test("permission exchanges and journal request links survive", () => {
  const mcpCaptures = captures.filter(({ label }) => /-mcp-\d+$/.test(label));
  assert(mcpCaptures.length, "capture an MCP scenario first");
  for (const cap of mcpCaptures) {
    const { stream, journal } = project(cap);
    const permission = stream.find(
      ({ kind }) => kind === "stdin control_response can_use_tool",
    );
    assert(
      permission?.values.some((value) =>
        value.startsWith(
          "response.request_id: uuid stdout control_request can_use_tool request_id ",
        ),
      ),
      cap.label,
    );
    for (const [index, { frame }] of cap.journal.entries()) {
      if (frame.type === "assistant" && Object.hasOwn(frame, "requestRef"))
        assert(
          journal[index].values.some((value) =>
            value.startsWith("requestRef: uuid journal api-request id "),
          ),
          cap.label,
        );
      if (frame.type === "api-request" && Object.hasOwn(frame, "base"))
        assert(
          journal[index].values.some((value) =>
            value.startsWith("base: uuid "),
          ),
          cap.label,
        );
    }
  }
});
