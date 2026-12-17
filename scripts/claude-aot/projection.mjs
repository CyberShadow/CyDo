export const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const safeName = (v) => /^[A-Za-z_$][\w$:-]*$/.test(v) && !uuid.test(v);
export const enumFields = new Set([
  "status",
  "task_type",
  "stop_reason",
  "subtype",
]);
export const sessionKeys = new Set(["session_id", "sessionId"]);
export const idKeys = new Set([
  "uuid",
  "parentUuid",
  "id",
  "base",
  "requestRef",
  "request_id",
  "leafUuid",
  "lastRowUuid",
  "promptUuid",
  "promptId",
  "turnPromptId",
  "sourceToolAssistantUUID",
]);
const usage = [
  "usage",
  "usage.cache_creation",
  "usage.iterations",
  "usage.output_tokens_details",
  "usage.server_tool_use",
];
const message = [
  "message",
  "message.content",
  "message.content[]",
  "message.content[].caller",
  ...usage.map((p) => "message." + p),
];
export const walked = {
  assistant: [...message, "tool_use_meta", "tool_use_meta[]"],
  user: [
    ...message,
    "origin",
    "permissionDecision",
    "turnPosition",
    "tool_result_meta",
    "tool_result_meta[]",
    "tool_result_meta[].permission_decision",
  ],
  system: [
    "additional_directories",
    "agents",
    "capabilities",
    "mcp_servers",
    "mcp_servers[]",
    "memory_paths",
    "plugins",
    "plugins[]",
    "skills",
    "slash_commands",
    "terminal_slash_commands",
    "tools",
    "tasks",
    "tasks[]",
    "patch",
  ],
  result: [
    ...usage,
    "origin",
    "permission_denials",
    "subagent_stats",
    "subagent_stats.by_type",
    "subagent_stats.killed",
    "subagent_stats.refused",
    "subagent_stats.requested",
  ],
  control_request: [
    "request",
    "request.mcp_server",
    "request.permission_suggestions",
    "request.permission_suggestions[]",
    "request.permission_suggestions[].rules",
    "request.permission_suggestions[].rules[]",
  ],
  control_response: [
    "response",
    "response.pending_permission_requests",
    "response.pending_user_dialog_requests",
    "response.response",
    "response.response.account",
    "response.response.agents",
    "response.response.agents[]",
    "response.response.available_output_styles",
    "response.response.capabilities",
    "response.response.commands",
    "response.response.commands[]",
    "response.response.commands[].aliases",
    "response.response.feedback_mode",
    "response.response.launcherSignInGuards",
    "response.response.models",
    "response.response.models[]",
    "response.response.models[].supportedEffortLevels",
    "response.response.work_in_flight",
    "response.response.work_in_flight.session_cron_list",
  ],
  "api-request": [
    "cacheControl",
    "cacheControl[]",
    "cacheControl[].path",
    "cacheControl[].value",
    "thread",
  ],
  attachment: [
    "attachment",
    "attachment.addedLines",
    "attachment.addedNames",
    "attachment.addedTypes",
    "attachment.builtInPluginTypes",
    "attachment.builtInTypes",
    "attachment.digests",
    "attachment.failedMcpServers",
    "attachment.identity",
    "attachment.names",
    "attachment.needsAuthMcpServers",
    "attachment.pendingMcpServers",
    "attachment.readdedNames",
    "attachment.removedNames",
    "attachment.removedTypes",
    "attachment.snapshot",
    "attachment.snapshot.additionalWorkingDirectories",
    "attachment.wireHiddenNames",
    "rendered",
    "rendered[]",
  ],
  "tools-used": ["tools"],
};
export const opaque = {
  // Inputs sent to tools.
  assistant: ["message.content[].input"],
  // Native tool results in stream and journal rows.
  user: ["message.content[].content", "tool_use_result", "toolUseResult"],
  // Tool inputs attached to the permission exchange.
  control_request: ["request.input"],
  // Tool inputs rewritten by the permission responder.
  control_response: ["response.response.updatedInput"],
  // Journal copy of the input sent to a tool.
  "call-started": ["input"],
  // Request options and message fragments sent to the API.
  "api-request": ["params", "tail"],
  // Serialized API message payload.
  "api-request-blob": ["message"],
  // API system blocks and tool declarations.
  "api-request-shape": ["shape"],
  // System prompt, tool declarations and context sent with the attachment.
  attachment: [
    "attachment.systemPrompt",
    "attachment.tools",
    "attachment.context",
  ],
  // Usage maps keyed by model name.
  result: ["modelUsage", "model_usage_since_last_result"],
  // Cumulative usage map keyed by model name.
  "cost-state": ["modelUsage"],
};

const toSets = (schema) =>
  new Map(
    Object.entries(schema).map(([type, paths]) => [type, new Set(paths)]),
  );
const walkSets = toSets(walked);
const opaqueSets = toSets(opaque);
export const pattern = (path) => path.replace(/\[\d+\]/g, "[]");

export function project({ frames, journal }) {
  const requests = new Map();
  const unclassified = new Set();
  function signature({ direction, frame }) {
    const type = safeName(frame.type) ? frame.type : "unknown";
    let subtype = frame.subtype;
    if (type === "control_request") {
      subtype = frame.request.subtype;
      requests.set(frame.request_id, subtype);
    }
    if (type === "control_response")
      subtype = requests.get(frame.response.request_id);
    const kind = [direction, type, subtype && safeName(subtype) ? subtype : ""]
      .filter(Boolean)
      .join(" ");
    const walk = walkSets.get(type);
    const hidden = opaqueSets.get(type);
    const keys = new Set();
    const values = new Set();
    const links = [];
    function visit(value, path, key) {
      if (value && typeof value === "object") {
        const container = pattern(path);
        if (path && !walk?.has(container)) {
          if (!hidden?.has(container)) unclassified.add(`${type} ${container}`);
          return;
        }
        if (Array.isArray(value)) {
          if (
            key === "capabilities" &&
            value.every((item) => typeof item === "string" && safeName(item))
          ) {
            for (const item of value) values.add(`${path}: ${item}`);
            return;
          }
          values.add(`${path}.length: ${value.length}`);
          value.forEach((item, index) => visit(item, `${path}[${index}]`, key));
          return;
        }
        for (const property of Object.keys(value).sort()) {
          if (!safeName(property)) continue;
          const childPath = path ? `${path}.${property}` : property;
          keys.add(childPath);
          visit(value[property], childPath, property);
        }
        return;
      }
      if (typeof value !== "string") return;
      const session = sessionKeys.has(key);
      if (session || (idKeys.has(key) && uuid.test(value))) {
        const defining =
          path === "uuid" ||
          key === "id" ||
          (path === "promptId" && type === "user") ||
          (session && type === "system" && subtype === "init") ||
          (type === "control_request" && path === "request_id");
        links.push({ path, value, defining });
      } else if ((key === "type" || enumFields.has(key)) && safeName(value))
        values.add(`${path}: ${value}`);
    }
    visit(frame, "", "");
    return { kind, keys: [...keys].sort(), values, links };
  }
  const rows = [...frames, ...journal].map(signature);
  const linksByValue = new Map();
  for (const [index, { kind, links }] of rows.entries()) {
    for (const link of links) {
      const occurrences = linksByValue.get(link.value) ?? [];
      occurrences.push({ ...link, index, anchor: `${kind} ${link.path}` });
      linksByValue.set(link.value, occurrences);
    }
  }
  const definitions = new Map();
  const linkedRows = new Map();
  for (const [value, occurrences] of linksByValue) {
    const definition =
      occurrences.find(({ defining }) => defining) ?? occurrences[0];
    definitions.set(value, definition);
    if (occurrences.some(({ index }) => index !== definition.index)) {
      const indices = linkedRows.get(definition.anchor) ?? [];
      indices.push(definition.index);
      linkedRows.set(definition.anchor, indices);
    }
  }
  const projected = rows.map(({ kind, keys, values, links }, index) => {
    for (const { path, value } of links) {
      const definition = definitions.get(value);
      if (index === definition.index && path === definition.path) {
        values.add(`${path}: uuid definition`);
      } else if (index === definition.index) {
        values.add(`${path}: uuid local ${definition.path}`);
      } else {
        const forward = index < definition.index;
        const lower = Math.min(index, definition.index);
        const upper = Math.max(index, definition.index);
        const offset = linkedRows
          .get(definition.anchor)
          .filter((position) => lower < position && position < upper).length;
        values.add(
          `${path}: uuid ${definition.anchor} ${forward ? "+" : "-"}${offset}`,
        );
      }
    }
    return { kind, keys, values: [...values].sort() };
  });
  return {
    stream: projected.slice(0, frames.length),
    journal: projected.slice(frames.length),
    unclassified: [...unclassified].sort(),
  };
}

export function journalRows(files) {
  return files.flatMap(({ name, raw }) =>
    raw
      .trimEnd()
      .split("\n")
      .map((text, index) => {
        try {
          const frame = JSON.parse(text);
          if (!frame || typeof frame.type !== "string") throw new Error();
          return { direction: "journal", frame };
        } catch {
          const line = index + 1;
          throw new SyntaxError(
            `malformed journal row in ${name} at line ${line}`,
            {
              cause: { line },
            },
          );
        }
      }),
  );
}

export const sameSignature = (before, after) =>
  before.signature === after.signature ? 1 : 0;

export function* align(before, after, score) {
  const best = Array.from(
    { length: before.length + 1 },
    () => new Float64Array(after.length + 1),
  );
  for (let i = before.length - 1; i >= 0; i--) {
    for (let j = after.length - 1; j >= 0; j--) {
      const weight = score(before[i], after[j]);
      best[i][j] = Math.max(
        best[i + 1][j],
        best[i][j + 1],
        weight > 0 ? weight + best[i + 1][j + 1] : 0,
      );
    }
  }
  let i = 0;
  let j = 0;
  while (i < before.length || j < after.length) {
    if (i < before.length && j < after.length) {
      const weight = score(before[i], after[j]);
      if (weight > 0 && best[i][j] === weight + best[i + 1][j + 1]) {
        yield [before[i++], after[j++]];
        continue;
      }
    }
    if (
      i < before.length &&
      (j === after.length || best[i + 1][j] >= best[i][j + 1])
    )
      yield [before[i++], undefined];
    else yield [undefined, after[j++]];
  }
}

function similarity(before, after) {
  if (before.row.kind !== after.row.kind) return 0;
  const left = new Set([...before.row.keys, ...before.row.values]);
  const right = new Set([...after.row.keys, ...after.row.values]);
  const shared = left.intersection(right).size;
  return 1 + shared / (left.size + right.size - shared);
}

export function* pairRows(oldEntries, newEntries) {
  let oldGap = [];
  let newGap = [];
  for (const [before, after] of align(oldEntries, newEntries, sameSignature)) {
    if (before && after) {
      yield* align(oldGap, newGap, similarity);
      yield [before, after];
      oldGap = [];
      newGap = [];
    } else if (before) oldGap.push(before);
    else newGap.push(after);
  }
  yield* align(oldGap, newGap, similarity);
}
