#!/usr/bin/env node
// Record verbatim OpenCode v2.5.1 SSE + history fixtures against tests/mock-api/server.mjs.
//
// Usage:
//   nix develop -ic node tests/data/opencode/record.mjs [path/to/opencode]
// Set OPENCODE_RECORD_CHILDREN=1 to record only the native child cases.
//
// If no binary path is given, builds `.#opencode-cli` via `nix build`.

import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repoDir = resolve(here, "../../..");

const SUBSCRIBED_TYPES = [
  "session.created",
  "session.forked",
  "session.revert.staged",
  "session.revert.cleared",
  "session.revert.committed",
  "session.inbox.enqueued",
  "session.inbox.delivered",
  "session.inbox.cancelled",
  "session.synthetic",
  "session.instructions.updated",
  "session.skill.activated",
  "session.execution.started",
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.interrupted",
  "session.step.started",
  "session.step.ended",
  "session.step.failed",
  "session.text.started",
  "session.text.delta",
  "session.text.ended",
  "session.reasoning.started",
  "session.reasoning.delta",
  "session.reasoning.ended",
  "session.tool.input.started",
  "session.tool.input.delta",
  "session.tool.input.ended",
  "session.tool.called",
  "session.tool.progress",
  "session.tool.success",
  "session.tool.failed",
  "session.retry.scheduled",
  "session.compaction.started",
  "session.compaction.delta",
  "session.compaction.ended",
  "session.compaction.failed",
  "permission.asked",
  "permission.replied",
  "form.created",
  "form.replied",
  "form.cancelled",
  "shell.created",
  "shell.exited",
  "shell.deleted",
  "experimental.job.updated",
];

let opencodeBin = process.argv[2];
if (!opencodeBin) {
  const out = execFileSync("nix", ["build", ".#opencode-cli", "--no-link", "--print-out-paths"], {
    cwd: repoDir,
    encoding: "utf8",
  }).trim();
  opencodeBin = join(out, "bin", "opencode");
}

// Record just the native child cases when updating Unit F fixtures.
const recordOnly = process.env.OPENCODE_RECORD_ONLY?.split(",");
const recordChildren = process.env.OPENCODE_RECORD_CHILDREN === "1";

const work = mkdtempSync(join(tmpdir(), "opencode-record-"));
const children = new Set();

function spawnManaged(cmd, args, opts = {}) {
  const child = spawn(cmd, args, { detached: true, ...opts });
  children.add(child);
  child.once("exit", () => children.delete(child));
  return child;
}

async function stopChild(child) {
  if (!children.has(child)) return;
  const exited = once(child, "exit");
  try {
    process.kill(-child.pid, "SIGTERM");
  } catch (e) {
    if (e.code !== "ESRCH") throw e;
  }
  await exited;
}

async function until(pred, label, timeoutMs = 20000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const val = await pred();
    if (val) return val;
    await sleep(50);
  }
  throw new Error("Timed out waiting for " + label);
}

// Minimal stdio MCP echo server exposing `Ask`.
const mcpScript = join(work, "mcp-echo.mjs");
writeFileSync(
  mcpScript,
  `import { createInterface } from "node:readline";
for await (const line of createInterface({ input: process.stdin })) {
  const { id, method, params } = JSON.parse(line);
  if (id === undefined) continue;
  const results = {
    initialize: () => ({
      protocolVersion: params.protocolVersion,
      capabilities: { tools: {} },
      serverInfo: { name: "cydo-fixture", version: "1" },
    }),
    "tools/list": () => ({
      tools: [{
        name: "Ask",
        description: "Ask a question",
        inputSchema: {
          type: "object",
          properties: { message: { type: "string" } },
          required: ["message"],
        },
      }],
    }),
    "tools/call": () => ({
      content: [{ type: "text", text: "MCP echo: " + params.arguments.message }],
    }),
  };
  const result = results[method]?.();
  process.stdout.write(
    JSON.stringify({
      jsonrpc: "2.0",
      id,
      ...(result ? { result } : { error: { code: -32601, message: "Method not found" } }),
    }) + "\\n",
  );
}
`,
);

try {
  // Start mock API with ephemeral OpenCode port
  const captureFile = join(work, "anthropic-capture.ndjson");
  writeFileSync(captureFile, "");
  const mockOut = [];
  const mock = spawnManaged(process.execPath, [resolve(repoDir, "tests/mock-api/server.mjs")], {
    env: {
      ...process.env,
      MOCK_API_PORT: "0",
      MOCK_OPENCODE_PORT: "0",
      MOCK_ANTHROPIC_CAPTURE: captureFile,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  mock.stdout.on("data", (d) => mockOut.push(d.toString()));
  mock.stderr.on("data", (d) => mockOut.push(d.toString()));

  const opencodePort = await until(() => {
    const text = mockOut.join("");
    const m = text.match(/Mock OpenCode API listening on http:\/\/127\.0\.0\.1:(\d+)/);
    return m ? Number(m[1]) : null;
  }, "mock OpenCode listener");

  const ws = join(work, "ws");
  const xdgConfig = join(work, "xdg-config");
  const xdgData = join(work, "xdg-data");
  const xdgState = join(work, "xdg-state");
  const xdgCache = join(work, "xdg-cache");
  for (const d of [ws, join(xdgConfig, "opencode"), xdgData, xdgState, xdgCache]) {
    mkdirSync(d, { recursive: true });
  }

  writeFileSync(
    join(xdgConfig, "opencode", "opencode.json"),
    JSON.stringify(
      {
        providers: {
          anthropic: {
            settings: {
              baseURL: `http://127.0.0.1:${opencodePort}/v1`,
              apiKey: "test-key-mock",
            },
            models: {
              "claude-sonnet-4-6": {
                id: "claude-sonnet-4-6",
                name: "Claude Sonnet 4.6",
                limit: { context: 200000, output: 16384 },
              },
            },
          },
        },
        model: "anthropic/claude-sonnet-4-6",
        small_model: "anthropic/claude-sonnet-4-6",
        update: "disable",
        lsp: false,
      },
      null,
      2,
    ),
  );

  const inlineConfig = {
    mcp: {
      mcp__cydo_: {
        type: "local",
        command: [process.execPath, mcpScript],
        codemode: false,
      },
    },
    permissions: [
      { action: "*", resource: "*", effect: "allow" },
      { action: "shell", resource: "*", effect: "ask" },
      { action: "mcp__cydo__*", resource: "*", effect: "allow" },
      { action: "question", resource: "*", effect: "deny" },
      { action: "subagent", resource: "*", effect: recordChildren ? "allow" : "deny" },
    ],
    ...(recordChildren && {
      experimental: { subagent_depth: 2 },
      agents: {
        general: {
          permissions: [{ action: "subagent", resource: "*", effect: "allow" }],
        },
      },
    }),
    update: "disable",
  };

  const password = "record-fixture-password";
  const auth = "Basic " + Buffer.from("opencode:" + password).toString("base64");
  let srv, url;
  async function startServer() {
    srv = spawnManaged(opencodeBin, ["serve", "--stdio", "--port", "0"], {
      cwd: ws,
      env: {
        ...process.env,
        HOME: work,
        XDG_CONFIG_HOME: xdgConfig,
        XDG_DATA_HOME: xdgData,
        XDG_STATE_HOME: xdgState,
        XDG_CACHE_HOME: xdgCache,
        OPENCODE_PASSWORD: password,
        OPENCODE_CONFIG_CONTENT: JSON.stringify(inlineConfig),
        OPENCODE_DISABLE_MODELS_FETCH: "1",
        OPENCODE_DISABLE_AUTOUPDATE: "1",
      },
      stdio: ["pipe", "pipe", "pipe"],
    });
    srv.stderr.resume();
    const [readyLine] = await once(createInterface({ input: srv.stdout }), "line");
    ({ url } = JSON.parse(readyLine));
  }
  await startServer();

  const apiRaw = async (method, path, body) => {
    const res = await fetch(url + path, {
      method,
      headers: { authorization: auth, "content-type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const raw = await res.text();
    if (!res.ok) throw new Error(`${method} ${path} -> ${res.status}: ${raw}`);
    return { status: res.status, raw, json: raw ? JSON.parse(raw) : null };
  };

  const query = SUBSCRIBED_TYPES.map((t) => "types=" + encodeURIComponent(t)).join("&");
  let allFrames, sseLoop, connectedRaw;
  async function subscribe() {
    allFrames = [];
    const sseRes = await fetch(`${url}/api/event?${query}`, {
      headers: { authorization: auth, accept: "text/event-stream" },
    });
    if (!sseRes.ok) {
      throw new Error(`SSE subscribe failed: ${sseRes.status} ${await sseRes.text()}`);
    }

    sseLoop = (async () => {
      const decoder = new TextDecoder();
      let buf = "";
      for await (const chunk of sseRes.body) {
        buf += decoder.decode(chunk, { stream: true });
        let idx;
        while ((idx = buf.indexOf("\n\n")) !== -1) {
          const frame = buf.slice(0, idx);
          buf = buf.slice(idx + 2);
          for (const line of frame.split("\n")) {
            if (line.startsWith("data:")) {
              const raw = line.slice(5).trim();
              allFrames.push({ raw, parsed: JSON.parse(raw) });
            }
          }
        }
      }
    })().catch(() => {});

    await until(() => allFrames.some((f) => f.parsed.type === "server.connected"), "server.connected");
    connectedRaw = allFrames[0].raw;
  }
  await subscribe();

  async function stopServer() {
    await apiRaw("POST", "/api/experimental/persistent-pty/shutdown").catch(() => {});
    const exited = once(srv, "exit");
    srv.stdin.end();
    const [code] = await exited;
    if (code !== 0) throw new Error(`OpenCode exited with code ${code}`);
    await sseLoop;
  }

  async function recordScenario(name, fn, directory = ws) {
    if (recordOnly && !recordOnly.includes(name)) return;
    if (name.startsWith("child-") !== recordChildren) return;
    const initialFrames = allFrames;
    const initialConnected = connectedRaw;
    const startIdx = allFrames.length;
    const created = await apiRaw("POST", "/api/session", {
      title: name,
      location: { directory },
    });
    const sid = created.json.data.id;
    const root = `/api/session/${sid}`;

    const waitEvent = async (type, afterIdx = startIdx, session = sid) =>
      until(() => {
        for (let i = afterIdx; i < allFrames.length; i++) {
          const ev = allFrames[i].parsed;
          if ((typeof type === "string" ? ev.type === type : type.test(ev.type)) && (ev.data?.sessionID === session || ev.data?.info?.metadata?.sessionID === session)) {
            return { index: i, event: ev };
          }
        }
        return null;
      }, `${name} ${type}`);

    const send = (text, id, delivery = "steer") =>
      apiRaw("POST", `${root}/prompt`, {
        id,
        text,
        delivery,
        metadata: { cydo: { source: "user" } },
      });

    const replyPermission = async (decision, afterIdx = startIdx) => {
      const { index, event } = await waitEvent("permission.asked", afterIdx);
      await apiRaw("POST", `${root}/permission/${event.data.id}/reply`, { decision });
      return index;
    };

    const children = async (parent = sid) => {
      const listing = await apiRaw("GET", `/api/session?parentID=${parent}`);
      return listing.json.data;
    };
    await fn({ sid, root, waitEvent, send, replyPermission, apiRaw, children });
    if (recordChildren) {
      async function recordChildrenOf(parent, label) {
        const listing = await apiRaw("GET", `/api/session?parentID=${parent}`);
        writeFileSync(join(here, `${label}.children.json`), listing.raw + "\n");
        for (const [index, child] of listing.json.data.entries()) {
          const childLabel = `${label}.child-${index}`;
          const history = await apiRaw("GET", `/api/session/${child.id}/message?order=asc&limit=200`);
          writeFileSync(join(here, `${childLabel}.history.json`), history.raw + "\n");
          if (name === "child-nested") await recordChildrenOf(child.id, childLabel);
        }
      }
      await recordChildrenOf(sid, name);
    }

    // Small settle so any trailing ephemeral events arrive before snapshot
    await sleep(100);
    const history = await apiRaw("GET", `${root}/message?order=asc&limit=200`);
    const slice = initialFrames.slice(startIdx).map((f) => f.raw);
    writeFileSync(join(here, `${name}.sse.ndjson`), [initialConnected, ...slice].join("\n") + "\n");
    writeFileSync(join(here, `${name}.history.json`), history.raw + "\n");
    console.log(`Recorded ${name}: ${slice.length} events, ${history.json.data.length} history records`);
  }

  if (recordChildren) {
    for (const scenario of ["approve", "deny", "interrupt", "follow-up", "owner-interrupt", "provider-failure", "nested", "instructions", "restart", "revert"]) {
      await recordScenario(`child-${scenario}`, async ({ root, send, waitEvent, apiRaw, children }) => {
        const terminal = /^session\.execution\.(succeeded|failed|interrupted)$/;
        const shell = "spawn task run command echo hello-child";
        let prompt = scenario === "nested" ? `spawn task ${shell}` : shell;
        if (scenario === "instructions") {
          const directory = join(ws, "instruction-fixture");
          mkdirSync(directory);
          writeFileSync(join(directory, "AGENTS.md"), "Use the child instruction fixture.\n");
          const path = join(directory, "data.txt");
          writeFileSync(path, "Contents of the child instruction fixture.\n");
          prompt = `spawn task read file ${path}`;
        }
        await send(prompt, `msg_fixture_spawn_${scenario}`);
        const [child] = await until(async () => {
          const sessions = await children();
          return sessions.length ? sessions : null;
        }, "native child session");
        const childPath = `/api/session/${child.id}`;
        const promptChild = (id, text) => apiRaw("POST", `${childPath}/prompt`, {
          id, text, delivery: "steer", metadata: { cydo: { source: "user", correlation_id: `correlation_${id}` } },
        });
        const wakeAfter = async (index) => {
          const wake = await waitEvent("session.execution.started", index + 1);
          return waitEvent("session.execution.succeeded", wake.index + 1);
        };

        if (scenario === "nested") {
          const [grandchild] = await until(async () => {
            const sessions = await children(child.id);
            return sessions.length ? sessions : null;
          }, "native grandchild session");
          const permission = await waitEvent("permission.asked", undefined, grandchild.id);
          await apiRaw("POST", `/api/session/${grandchild.id}/permission/${permission.event.data.id}/reply`, { decision: "once" });
          const done = await waitEvent("session.execution.succeeded", permission.index, grandchild.id);
          const childWake = await waitEvent("session.execution.succeeded", done.index + 1, child.id);
          await wakeAfter(childWake.index);
          return;
        }

        if (scenario === "instructions") {
          const synthetic = await waitEvent("session.synthetic", undefined, child.id);
          const done = await waitEvent("session.execution.succeeded", synthetic.index + 1, child.id);
          await wakeAfter(done.index);
          return;
        }
        const permission = await waitEvent("permission.asked", undefined, child.id);
        const firstOwnerTurn = await waitEvent("session.execution.succeeded");
        const steer = 'reply with "child steer arrived"';
        if (scenario === "approve") {
          const held = await apiRaw("GET", `${childPath}/message?order=asc&limit=200`);
          writeFileSync(join(here, "child-approve.child-0.held.history.json"), held.raw + "\n");
          await promptChild("msg_fixture_child_steer", steer);
        }
        if (scenario === "follow-up") {
          await send(`spawn task again ${steer}`, "msg_fixture_parent_follow_up");
          await waitEvent("session.inbox.enqueued", permission.index + 1, child.id);
          await waitEvent("session.execution.succeeded", firstOwnerTurn.index + 1);
        }
        if (scenario === "owner-interrupt") {
          await send("stall session before response headers", "msg_fixture_owner_interrupt");
          await waitEvent("session.execution.started", firstOwnerTurn.index + 1);
          await apiRaw("POST", `${root}/interrupt`);
          await waitEvent("session.execution.interrupted", firstOwnerTurn.index + 1);
        }
        if (scenario === "interrupt") {
          await apiRaw("POST", `${childPath}/interrupt`);
        } else {
          await apiRaw("POST", `${childPath}/permission/${permission.event.data.id}/reply`, {
            decision: scenario === "deny" ? "reject" : "once",
          });
        }
        const done = await waitEvent(terminal, permission.index, child.id);
        await wakeAfter(done.index);
        if (scenario === "revert") {
          const pre = await apiRaw("GET", `${childPath}/message?order=asc&limit=200`);
          const owner = await apiRaw("GET", `${root}/message?order=asc&limit=200`);
          writeFileSync(join(here, "child-revert.child-0.pre-revert.history.json"), pre.raw + "\n");
          writeFileSync(join(here, "child-revert.pre-revert.history.json"), owner.raw + "\n");
          const first = pre.json.data[0];
          if (first?.type !== "user") throw new Error("Expected first child record to be a user");
          const mark = allFrames.length;
          await apiRaw("POST", `${childPath}/revert/stage`, { messageID: first.id, files: false });
          await apiRaw("POST", `${childPath}/revert/commit`);
          await waitEvent("session.revert.committed", mark, child.id);
        }
        if (scenario === "restart") {
          const openingPath = `${childPath}/message?order=asc&limit=200`;
          const before = await apiRaw("GET", openingPath);
          await stopServer();
          await startServer();
          await subscribe();
          const opening = await apiRaw("GET", openingPath);
          await sleep(500);
          const quiescent = await apiRaw("GET", openingPath);
          if (before.raw !== opening.raw || opening.raw !== quiescent.raw ||
              allFrames.some(({ parsed }) => parsed.type.startsWith("session.execution."))) {
            throw new Error("OpenCode stdio restart changed the session before a prompt");
          }
          const watermark = await apiRaw("GET", `${childPath}/message?order=desc&limit=1`);
          writeFileSync(join(here, "child-restart.child-0.opening.history.json"), opening.raw + "\n");
          writeFileSync(join(here, "child-restart.child-0.watermark.json"), watermark.raw + "\n");
          console.log("OpenCode stdio restart stayed quiescent before the child prompt");
          await promptChild("msg_fixture_child_restart", 'reply with "restarted child reply"');
          const terminal = await waitEvent("session.execution.succeeded", 0, child.id);
          await wakeAfter(terminal.index);
          const restarted = allFrames.map(({ raw }) => raw);
          writeFileSync(join(here, "child-restart.restarted.sse.ndjson"), restarted.join("\n") + "\n");
        }
        if (scenario === "approve" || scenario === "provider-failure") {
          const fails = scenario === "provider-failure";
          await promptChild(
            fails ? "msg_fixture_child_failure" : "msg_fixture_child_idle",
            fails ? "CRITICAL: Respond with TEXT ONLY. COMPACT_FAILURE_FIXTURE" : 'reply with "idle child reply"',
          );
          const second = await waitEvent(
            fails ? "session.execution.failed" : "session.execution.succeeded",
            done.index + 1,
            child.id,
          );
          await wakeAfter(second.index);
        }
      });
    }
  }

  await recordScenario("text", async ({ send, waitEvent }) => {
    await send('reply with "hello-opencode"', "msg_fixture_text_1");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("reasoning", async ({ send, waitEvent }) => {
    await send("narration fixture", "msg_fixture_reasoning_1");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("shell", async ({ send, waitEvent, replyPermission }) => {
    await send("run command echo hello-shell", "msg_fixture_shell_1");
    await replyPermission("once");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("shell-exit", async ({ send, waitEvent, replyPermission }) => {
    await send("run command echo partial; exit 3", "msg_fixture_shell_exit_1");
    await replyPermission("once");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("shell-semantic", async ({ send, waitEvent, replyPermission }) => {
    writeFileSync(join(ws, "empty.md"), "");
    writeFileSync(join(ws, "example.md"), "# Shell output\n\n3. Keep the marker\n");
    writeFileSync(join(ws, "a.d"), "int value;\n");
    execFileSync("git", ["init", "-q"], { cwd: ws });
    execFileSync("git", ["add", "empty.md", "example.md", "a.d"], { cwd: ws });
    execFileSync("git", [
      "-c", "user.name=Fixture Recorder", "-c", "user.email=fixture@example.invalid",
      "commit", "-qm", "Add shell fixtures",
    ], { cwd: ws });

    let afterIdx;
    for (const [index, command] of [
      "git diff",
      "git show HEAD:empty.md",
      "git show HEAD:example.md",
      "cat a.d",
    ].entries()) {
      await send(`run command ${command}`, `msg_fixture_shell_semantic_${index}`);
      const permission = await replyPermission("once", afterIdx);
      const done = await waitEvent("session.execution.succeeded", permission + 1);
      afterIdx = done.index + 1;
    }
  });

  await recordScenario("mcp-ask", async ({ send, waitEvent }) => {
    await send("call ask hello from opencode", "msg_fixture_mcp_1");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("write-edit", async ({ send, waitEvent }) => {
    await send("create file notes.txt with content hello world", "msg_fixture_write_1");
    const first = await waitEvent("session.execution.succeeded");
    await send("edit file notes.txt replace world with opencode", "msg_fixture_edit_1");
    await waitEvent("session.execution.succeeded", first.index + 1);
  });

  if (!recordChildren && (!recordOnly || recordOnly.includes("git-write"))) {
    const gitWs = join(work, "git-workspace");
    mkdirSync(gitWs);
    execFileSync("git", ["init", "-q", gitWs]);
    execFileSync("git", ["-C", gitWs, "-c", "user.name=Fixture", "-c",
      "user.email=fixture@example.invalid", "commit", "-qm", "Baseline", "--allow-empty"]);
    await recordScenario("git-write", async ({ root, send, waitEvent, replyPermission, apiRaw }) => {
      await send("create file written.txt with content hello world", "msg_fixture_git_1");
      const write = await waitEvent("session.step.ended");
      if (!write.event.data.files?.includes("written.txt"))
        throw new Error("Expected a Git snapshot for the written.txt write step");
      const first = await waitEvent("session.execution.succeeded", write.index);
      await send("edit file written.txt replace world with opencode", "msg_fixture_git_2");
      const edit = await waitEvent("session.execution.succeeded", first.index + 1);
      await send("run command echo shell > shell.txt", "msg_fixture_git_3");
      await replyPermission("once", edit.index + 1);
      const shell = await waitEvent("session.execution.succeeded", edit.index + 1);
      await apiRaw("POST", `${root}/revert/stage`, { messageID: "msg_fixture_git_2", files: true });
      const stage = await waitEvent("session.revert.staged", shell.index + 1);
      if (!stage.event.data.revert.files?.some((diff) => diff.file === "written.txt"))
        throw new Error("Expected a staged file diff for written.txt");
    }, gitWs);
  }

  if (!recordChildren && (!recordOnly || recordOnly.includes("git-failed-step"))) {
    const gitWs = join(work, "git-failed-workspace");
    mkdirSync(gitWs);
    execFileSync("git", ["init", "-q", gitWs]);
    execFileSync("git", ["-C", gitWs, "-c", "user.name=Fixture", "-c",
      "user.email=fixture@example.invalid", "commit", "-qm", "Baseline", "--allow-empty"]);
    await recordScenario("git-failed-step", async ({ root, send, waitEvent, replyPermission, apiRaw }) => {
      await send("run command printf interrupted > written.txt; sleep 60", "msg_fixture_failed_git");
      const permission = await replyPermission("once");
      await until(() => existsSync(join(gitWs, "written.txt")), "shell write");
      await apiRaw("POST", `${root}/interrupt`);
      const failed = await waitEvent("session.step.failed", permission);
      const terminal = await waitEvent("session.execution.interrupted", failed.index);
      const pre = await apiRaw("GET", `${root}/message?order=asc&limit=200`);
      const assistant = pre.json.data.find((r) => r.type === "assistant");
      if (JSON.stringify(assistant.snapshot?.files) !== '["written.txt"]' || !assistant.error)
        throw new Error("Expected failed assistant history snapshot, got " + JSON.stringify(assistant));
      await apiRaw("POST", `${root}/revert/stage`, { messageID: "msg_fixture_failed_git", files: true });
      const stage = await waitEvent("session.revert.staged", terminal.index);
      if (!stage.event.data.revert.files?.some((diff) => diff.file === "written.txt"))
        throw new Error("Native staged revert omitted written.txt");
    }, gitWs);
  }

  await recordScenario("fork-revert", async ({ sid, root, send, waitEvent, apiRaw }) => {
    const historyPath = (path) => `${path}/message?order=asc&limit=200`;
    const save = (suffix, raw) => writeFileSync(join(here, `fork-revert.${suffix}`), raw + "\n");
    await send('reply with "fork-one"', "msg_fixture_fr_1");
    const first = await waitEvent("session.execution.succeeded");
    await send('reply with "fork-two"', "msg_fixture_fr_2");
    const second = await waitEvent("session.execution.succeeded", first.index + 1);
    for (const [label, before] of [["first-user", "msg_fixture_fr_1"], ["turn", "msg_fixture_fr_2"], ["full", undefined]]) {
      const fork = await apiRaw("POST", `${root}/fork`, { before });
      const id = fork.json.data.id;
      const path = `/api/session/${id}`;
      const prefix = `fork-${label}`;
      save(`${prefix}.json`, fork.raw);
      const forked = await waitEvent("session.forked", second.index + 1, id);
      if (forked.event.data.parentID !== sid) throw new Error("Unexpected fork parent");
      const notice = await waitEvent("session.inbox.enqueued", forked.index + 1, id);
      if (notice.event.data.item.type !== "synthetic") throw new Error("Expected a fork notice");
      const mark = allFrames.length;
      save(`${prefix}.opening.history.json`, (await apiRaw("GET", historyPath(path))).raw);
      save(`${prefix}.opening.inbox.json`, (await apiRaw("GET", `${path}/inbox`)).raw);
      if (allFrames.slice(mark).some(({ parsed }) => parsed.data?.sessionID === id))
        throw new Error("Fork changed while opening");
      await apiRaw("POST", `${path}/prompt`, {
        id: `msg_fixture_fr_fork_${label}`,
        text: `reply with "fork-${label}"`,
        delivery: "steer",
        metadata: { cydo: { source: "user" } },
      });
      await waitEvent("session.execution.succeeded", mark, id);
      save(`${prefix}.history.json`, (await apiRaw("GET", historyPath(path))).raw);
      save(`${prefix}.sse.ndjson`, [connectedRaw, ...allFrames.slice(mark).map(({ raw }) => raw)].join("\n"));
    }
    save("pre-revert.history.json", (await apiRaw("GET", historyPath(root))).raw);
    const mark = allFrames.length;
    await apiRaw("POST", `${root}/revert/stage`, { messageID: "msg_fixture_fr_2", files: false });
    await apiRaw("POST", `${root}/revert/commit`);
    const committed = await waitEvent("session.revert.committed", mark);
    await send('reply with "after-revert"', "msg_fixture_fr_3");
    await waitEvent("session.execution.succeeded", committed.index + 1);
  });

  await recordScenario("failed-tool", async ({ send, waitEvent }) => {
    await send("read file nonexistent-file-for-fixture.txt", "msg_fixture_fail_1");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("steer-queue", async ({ send, waitEvent, replyPermission }) => {
    await send("run command echo steering-tool-done", "msg_fixture_sq_1");
    await waitEvent("permission.asked");
    await send('reply with "steer-reply"', "msg_fixture_steer", "steer");
    await send('reply with "queue-reply"', "msg_fixture_queue", "queue");
    await replyPermission("once");
    await waitEvent("session.execution.succeeded");
  });

  await recordScenario("interrupt", async ({ root, send, waitEvent, apiRaw }) => {
    const beforeLines = readFileSync(captureFile, "utf8").split("\n").filter(Boolean).length;
    await send("stall session before response headers", "msg_fixture_int_1");
    await until(() => {
      const lines = readFileSync(captureFile, "utf8").split("\n").filter(Boolean);
      if (lines.length <= beforeLines) return false;
      const req = JSON.parse(lines.at(-1));
      const lastUser = (req.messages || []).findLast((m) => m.role === "user");
      if (!lastUser) return false;
      const blocks = typeof lastUser.content === "string"
        ? [lastUser.content]
        : (lastUser.content || [])
            .filter((b) => b.type === "text" && typeof b.text === "string")
            .map((b) => b.text);
      return blocks.at(-1) === "stall session before response headers";
    }, "stalled provider request");
    await apiRaw("POST", `${root}/interrupt`);
    await waitEvent("session.execution.interrupted");
  });

  await recordScenario("background-shell", async ({ send, waitEvent, replyPermission }) => {
    await send("run background command sleep 1; echo bg-done", "msg_fixture_bg_1");
    await replyPermission("once");
    const first = await waitEvent("session.execution.succeeded");
    await waitEvent("session.execution.succeeded", first.index + 1);
  });

  await stopServer();
} finally {
  await Promise.all([...children].map((c) => stopChild(c)));
  rmSync(work, { recursive: true, force: true });
}
