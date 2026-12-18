import assert from "node:assert/strict";
import { appendFileSync, readFileSync, writeSync } from "node:fs";
import { createInterface } from "node:readline";
import childProcess from "node:child_process";
import { once } from "node:events";
import { syncBuiltinESMExports } from "node:module";
import { pathToFileURL } from "node:url";

const tools = ["late", "honoured", "ok", "bogus", "twice", "broken"];
const ok = { content: [{ type: "text", text: "ok" }] };

if (process.argv[2] === "mcp-server") {
  const delayed = new Map();
  function reply(id, result) {
    writeSync(1, JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
  }
  for await (const line of createInterface({ input: process.stdin })) {
    const message = JSON.parse(line);
    appendFileSync(process.env.PROBE_LOG, JSON.stringify({ pid: process.pid, ...message }) + "\n");
    const { id, method, params } = message;
    if (method === "initialize") {
      reply(id, {});
    } else if (method === "tools/list") {
      reply(id, { tools: tools.map((name) => ({ name, description: name, inputSchema: { type: "object" } })) });
    } else if (method === "tools/call") {
      switch (params.name) {
        case "late":
        case "twice":
          delayed.set(id, params.name);
          break;
        case "honoured":
          break;
        case "ok":
          reply(id, ok);
          break;
        case "bogus":
          reply(-1, ok);
          break;
        case "broken":
          writeSync(1, "{invalid JSON}\n");
          process.exit(17);
      }
    } else if (method === "notifications/cancelled") {
      const requestId = params.requestId;
      if (delayed.has(requestId)) {
        reply(requestId, ok);
        if (delayed.get(requestId) === "twice") reply(requestId, ok);
        delayed.delete(requestId);
      }
    }
  }
} else {
  const [, , extension, log] = process.argv;
  let serial = 0;
  const shutdown = [];
  const timeout = setTimeout(() => {
    console.error("Pi bridge probe timed out");
    process.exit(1);
  }, Number(process.argv[4]));

  async function bridge(observeChild = () => {}) {
    const registered = new Map();
    const handlers = new Map();
    const { default: activate } = await import(pathToFileURL(extension).href + "?probe=" + ++serial);
    const spawn = childProcess.spawn;
    childProcess.spawn = (...args) => {
      const child = spawn(...args);
      observeChild(child);
      return child;
    };
    syncBuiltinESMExports();
    let allTools = [];
    let activeTools = [];
    try {
      await activate({
        registerTool: (tool) => {
          assert.equal(tool.exposure, "model-only");
          registered.set(tool.name, tool);
        },
        registerCommand() {},
        getAllTools: () => allTools,
        getActiveTools: () => [...activeTools],
        setActiveTools: (names) => {
          activeTools = [...names];
        },
        on: (event, cb) => {
          assert.ok(event === "session_shutdown" || event === "before_agent_start", event);
          if (event === "session_shutdown") shutdown.push(cb);
          else handlers.set(event, cb);
        },
      });
    } finally {
      childProcess.spawn = spawn;
      syncBuiltinESMExports();
    }
    const call = (tool, signal) => registered.get("mcp__cydo__" + tool).execute(tool, {}, signal);
    call.registered = registered;
    call.runBeforeAgentStart = (tools, active) => {
      allTools = tools;
      activeTools = [...active];
      const notices = [];
      handlers.get("before_agent_start")({}, {
        ui: { notify: (message, type) => notices.push({ message, type }) },
      });
      return { notices, active: activeTools };
    };
    return call;
  }

  async function cancel(call, tool) {
    const controller = new AbortController();
    const reason = new Error("cancel " + tool);
    const rejected = assert.rejects(call(tool, controller.signal), (error) => error === reason);
    controller.abort(reason);
    await rejected;
  }

  function records() {
    return readFileSync(log, "utf8").trim().split("\n").map(JSON.parse);
  }

  try {
    let call = await bridge();
    await cancel(call, "late");
    assert.deepEqual(await call("ok"), ok);
    assert.deepEqual(records().slice(-3).map((r) => r.params.name ?? r.method),
      ["late", "notifications/cancelled", "ok"]);

    call = await bridge();
    const heldForBogus = assert.rejects(call("honoured"), /Unexpected MCP response ID -1/);
    await assert.rejects(call("bogus"), /Unexpected MCP response ID -1/);
    await heldForBogus;
    await assert.rejects(call("ok"), /Unexpected MCP response ID -1/);

    call = await bridge();
    const heldForTwice = assert.rejects(call("honoured"), /Unexpected MCP response ID/);
    await cancel(call, "twice");
    await heldForTwice;
    await assert.rejects(call("ok"), /Unexpected MCP response ID/);

    call = await bridge();
    await cancel(call, "honoured");
    assert.deepEqual(await call("ok"), ok);
    const settled = new AbortController();
    assert.deepEqual(await call("ok", settled.signal), ok);
    const cancellations = records().filter((r) => r.method === "notifications/cancelled").length;
    settled.abort();
    assert.deepEqual(await call("ok"), ok);
    assert.equal(records().filter((r) => r.method === "notifications/cancelled").length, cancellations);

    let closed;
    call = await bridge((child) => { closed = once(child, "close"); });
    let firstError;
    await assert.rejects(call("broken"), (error) => {
      firstError = error;
      return error instanceof SyntaxError;
    });
    assert.deepEqual(await closed, [17, null]);
    await assert.rejects(call("ok"), (error) => error === firstError);

    // B7: bridge tools register as model-only and collision guard warns once and deactivates foreign mcp__cydo__* tools.
    call = await bridge();
    const bridgeTools = [...call.registered.values()].map((t) => ({
      name: t.name,
      exposure: t.exposure,
      sourceInfo: { path: extension },
    }));
    assert.ok(bridgeTools.length > 0 && bridgeTools.every((t) => t.exposure === "model-only"));
    const foreignTools = [
      ...bridgeTools,
      { name: "mcp__cydo__foreign", exposure: "direct", sourceInfo: { path: "/other/mcp.json" } },
      { name: "mcp__other__ping", exposure: "direct", sourceInfo: { path: "/other/mcp.json" } },
    ];
    const firstTurn = call.runBeforeAgentStart(foreignTools, [
      "read", "mcp__cydo__ok", "mcp__cydo__foreign", "mcp__other__ping",
    ]);
    assert.equal(firstTurn.notices.length, 1);
    assert.equal(firstTurn.notices[0].type, "warning");
    assert.match(firstTurn.notices[0].message, /mcp__cydo__foreign/);
    assert.deepEqual(firstTurn.active, ["read", "mcp__cydo__ok", "mcp__other__ping"]);
    // Second turn with the same foreign tool re-filters active tools without duplicating the warning.
    const secondTurn = call.runBeforeAgentStart(foreignTools, [
      "read", "mcp__cydo__ok", "mcp__cydo__foreign", "mcp__other__ping",
    ]);
    assert.equal(secondTurn.notices.length, 0);
    assert.deepEqual(secondTurn.active, ["read", "mcp__cydo__ok", "mcp__other__ping"]);
    // A foreign mcp__cydo__* tool registered later is warned once and removed on the following turn.
    const lateTools = [
      ...foreignTools,
      { name: "mcp__cydo__late_foreign", exposure: "direct", sourceInfo: { path: "/other/mcp.json" } },
    ];
    const thirdTurn = call.runBeforeAgentStart(lateTools, [
      "read", "mcp__cydo__ok", "mcp__cydo__late_foreign", "mcp__other__ping",
    ]);
    assert.equal(thirdTurn.notices.length, 1);
    assert.equal(thirdTurn.notices[0].type, "warning");
    assert.match(thirdTurn.notices[0].message, /mcp__cydo__late_foreign/);
    assert.deepEqual(thirdTurn.active, ["read", "mcp__cydo__ok", "mcp__other__ping"]);
    const fourthTurn = call.runBeforeAgentStart(lateTools, [
      "read", "mcp__cydo__ok", "mcp__cydo__late_foreign", "mcp__other__ping",
    ]);
    assert.equal(fourthTurn.notices.length, 0);
    assert.deepEqual(fourthTurn.active, ["read", "mcp__cydo__ok", "mcp__other__ping"]);

    console.log(JSON.stringify({ cases: ["B1", "B2", "B3", "B4", "B5", "B6", "B7"] }));
  } finally {
    for (const close of shutdown) close();
    clearTimeout(timeout);
  }
}
