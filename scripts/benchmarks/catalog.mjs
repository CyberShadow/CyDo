import { EventEmitter, once } from "node:events";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { setImmediate } from "node:timers/promises";

import { preview } from "../../web/node_modules/vite/dist/node/index.js";
import { WebSocketServer } from "../../web/node_modules/ws/wrapper.mjs";

import config from "./catalog.config.mjs";
import { launchChromium, makeProxy, networkOptions } from "./task-list.mjs";
import {
  symbolize,
  validateCatalogTrial,
  validateCpuProfile,
  writeCatalogRun,
} from "./catalog-run.mjs";

const [output, runCount = "5"] = process.argv.slice(2);
assert(output, "Specify an output directory");
assert(!existsSync(output), "output must be a new path");
const runs = Number(runCount);
assert(Number.isSafeInteger(runs) && runs >= 0);
const fingerprint = (
  await readFile("web/src/generated/protocol.ts", "utf8")
).match(/PROTOCOL_FINGERPRINT = "([^"]+)"/)[1];

const buckets = [[], [], [], []];
const projects = ["frontend", "runtime", "cli", "storage"].map((name) => ({
  name,
  path: `/home/bench/work/acme-platform/${name}`,
  exists: true,
  virtual: false,
}));
const workspace = "platform";
const secondWorkspace = "systems";
const importCapabilities = {
  send: false,
  interrupt: false,
  stop: false,
  resume: false,
  fork: false,
  undo: false,
  edit_message: false,
  edit_raw_event: false,
  unsend: false,
  draft: false,
  configure: false,
  respond: false,
  approve_retry: false,
  manage: false,
  promote: true,
  ask_target: false,
  file_revert: false,
  background_tool_call: false,
};
const sessionCapabilities = {
  ...importCapabilities,
  send: true,
  interrupt: true,
  stop: true,
  resume: true,
  fork: true,
  undo: true,
  draft: true,
  configure: true,
  respond: true,
  approve_retry: true,
  manage: true,
  promote: false,
  ask_target: true,
};
for (let tid = 1; tid <= 60000; tid++) {
  const parent =
    tid <= 1600 || tid > 59600
      ? 0
      : tid <= 28900
        ? 1 + ((tid - 1601) % 1600)
        : 1 + ((tid - 28901) % 1600);
  const project = projects[((parent || tid) - 1) % projects.length];
  const bucket =
    tid <= 1600
      ? 0
      : tid > 28900 && tid <= 59600
        ? 3
        : parent <= 8 && parent
          ? 1
          : 2;
  const status =
    tid > 59600
      ? "importable"
      : tid % 31 === 0
        ? "failed"
        : tid % 11 === 0
          ? "pending"
          : "completed";
  buckets[bucket].push({
    tid,
    ...(tid <= 8 ? { alive: true } : {}),
    ...(status !== "pending" && status !== "importable"
      ? { resumable: true }
      : {}),
    ...(tid <= 8 ? { isProcessing: true, canKill: true } : {}),
    capabilities:
      status === "importable" ? importCapabilities : sessionCapabilities,
    title: `${["Review", "Investigate", "Implement", "Verify"][tid % 4]} ${project.name} regression in asynchronous task lifecycle (#${tid})`,
    workspace: projects.indexOf(project) < 2 ? workspace : secondWorkspace,
    project_path: project.path,
    ...(parent ? { parent_tid: parent } : {}),
    child_count: 0,
    ...(tid % 13 === 0
      ? { effective_cwd: `${project.path}/worktrees/${tid}` }
      : {}),
    ...(parent ? { relation_type: "spawned" } : {}),
    status,
    task_type: parent ? "quick_research" : "plan",
    agent_name: tid % 7 ? "codex" : "claude",
    driver: tid % 7 ? "codex" : "claude",
    ...(bucket === 3 ? { archived: true } : {}),
    ...(tid % 151 === 0
      ? {
          draft:
            "Follow up with the reproduction and confirm the failing case.",
        }
      : {}),
    last_active: 1700000000000 + tid * 195,
  });
}
for (const row of buckets.flat())
  if (row.parent_tid) buckets[0][row.parent_tid - 1].child_count++;
for (const bucket of buckets)
  bucket.sort(
    (a, b) => (a.parent_tid ?? 0) - (b.parent_tid ?? 0) || a.tid - b.tid,
  );
const rowsByTid = new Map(buckets.flat().map((row) => [row.tid, row]));
function* packets(focus) {
  const closure = new Set();
  if (rowsByTid.has(focus)) {
    for (
      let row = rowsByTid.get(focus);
      row;
      row = rowsByTid.get(row.parent_tid)
    )
      closure.add(row.tid);
    for (const row of rowsByTid.values())
      if (row.parent_tid === focus) closure.add(row.tid);
  }
  for (const [index, bucket] of buckets.entries()) {
    const tasks =
      index === 0
        ? bucket.concat(
            [...closure]
              .map((tid) => rowsByTid.get(tid))
              .filter((row) => !bucket.includes(row)),
          )
        : bucket.filter(({ tid }) => !closure.has(tid));
    yield {
      count: tasks.length,
      payload: JSON.stringify({
        type: "tasks_list",
        complete: index === buckets.length - 1,
        ...(index === buckets.length - 1 ? { catalog_rev: 0, catalog_epoch: "synthetic" } : {}),
        draft_images_seq: 0,
        tasks,
      }),
    };
  }
}
const hello = JSON.stringify({
  type: "server_status",
  protocol_fingerprint: fingerprint,
  build_id: "",
  auth_enabled: false,
  dev_mode: false,
  heic_conversion: { available: false },
  ui: {
    sidebar: { sort: "activity", order: "newest_first" },
    history: { initial_events: 300 },
    usage: { coloring: "percent", remaining: true },
  },
});
const workspaces = JSON.stringify({
  type: "workspaces_list",
  workspaces: [workspace, secondWorkspace].map((name, index) => ({
    name,
    projects: projects.slice(index * 2, index * 2 + 2),
    default_agent: "codex",
    default_task_type: "plan",
  })),
});
const route = process.env.BENCH_ROUTE ?? "/platform/frontend";
assert(
  route.startsWith("/") && !route.startsWith("//"),
  "BENCH_ROUTE must be a local path",
);
const search = process.env.BENCH_SEARCH ?? "0";
assert(search === "0" || search === "1", "BENCH_SEARCH must be 0 or 1");
const network = networkOptions();
const server = await preview(config);
const upstream = new URL(
  `http://127.0.0.1:${server.httpServer.address().port}`,
);
const proxy = await makeProxy(upstream, undefined, network);
const proxyOrigin = `http://127.0.0.1:${proxy.address().port}`;
const wss = new WebSocketServer({ server: server.httpServer, path: "/_/ws" });
const connections = new EventEmitter();
wss.on("connection", (socket, request) => {
  socket.on("error", (error) => console.error(error));
  const query = new URL(request.url, upstream).searchParams;
  if (query.get("feed") === "attention") {
    socket.send(JSON.stringify({ type: "attention_snapshot", tids: [] }));
    return;
  }
  socket.on("message", (payload) => {
    const { type, tid } = JSON.parse(payload);
    if (type !== "request_history" || !rowsByTid.has(tid)) return;
    socket.send(
      JSON.stringify({
        type: "task_details",
        tid,
        details: {
          ...(tid <= 8 ? { input_state: "ready", killScope: "session" } : {}),
        },
      }),
    );
    socket.send(
      JSON.stringify({
        type: "task_history_start",
        tid,
        total: 0,
        window_start: 0,
        history_length: 0,
      }),
    );
    socket.send(JSON.stringify({ type: "task_history_end", tid }));
  });
  socket.send(hello);
  socket.send(workspaces);
  connections.emit("app", socket, Number(query.get("focus")));
});
const browser = await launchChromium();

async function sample(profile = false) {
  const context = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    serviceWorkers: "block",
  });
  try {
    const page = await context.newPage();
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (message) => {
      if (message.type() === "error") errors.push(message.text().slice(0, 400));
    });
    const admitted = once(connections, "app", {
      signal: AbortSignal.timeout(30_000),
    }).catch((error) => {
      throw new Error("Missing synthetic application WebSocket", {
        cause: error,
      });
    });
    const [[socket, focus]] = await Promise.all([
      admitted,
      page.goto(proxyOrigin + route),
    ]);
    await page.locator(route === "/" ? ".welcome-page" : ".sidebar").waitFor();
    if (search === "1") {
      await page.keyboard.press("Control+k");
      await page.locator(".search-popup").waitFor();
      await page.locator(".search-popup .search-input").fill("regression");
    }
    const cdp = await context.newCDPSession(page);
    let navigationStart;
    if (profile) {
      await cdp.send("Performance.enable");
      const { metrics } = await cdp.send("Performance.getMetrics");
      navigationStart = metrics.find(
        ({ name }) => name === "NavigationStart",
      ).value;
      await cdp.send("Profiler.enable");
      await cdp.send("Profiler.setSamplingInterval", { interval: 250 });
      await cdp.send("Profiler.start");
    }
    const packetSizes = { counts: [], bytes: [] };
    for (const { count, payload } of packets(focus)) {
      packetSizes.counts.push(count);
      packetSizes.bytes.push(Buffer.byteLength(payload));
      socket.send(payload, { binary: true });
      await setImmediate();
    }
    try {
      await page.waitForFunction(
        () =>
          performance.getEntriesByName("cydo:tasks-list:complete", "mark")
            .length > 0,
        null,
        { timeout: 90_000 },
      );
    } catch (error) {
      throw new Error(JSON.stringify(errors), { cause: error });
    }
    const result = await page.evaluate(async () => {
      await new Promise((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(resolve)),
      );
      return {
        marks: performance
          .getEntriesByType("mark")
          .filter(({ name }) => name === "cydo:tasks-list:complete")
          .map(({ name, startTime }) => [name, startTime]),
        spans: performance
          .getEntriesByType("measure")
          .filter(({ name }) => name.startsWith("cydo:tasks-list:"))
          .map(({ name, startTime, duration }) => [
            name.slice("cydo:tasks-list:".length),
            startTime,
            duration,
          ]),
        sidebarRows: document.querySelectorAll(".sidebar-item").length,
        welcomeMounted: !!document.querySelector(".welcome-page"),
      };
    });
    validateCatalogTrial(result, packetSizes.counts.length, route);
    assert(!errors.length, JSON.stringify(errors));

    if (!profile) return result;
    const { profile: profileData } = await cdp.send("Profiler.stop");
    validateCpuProfile(profileData);
    result.navigationStart = navigationStart;
    await cdp.send("HeapProfiler.collectGarbage");
    result.retainedHeap = await cdp.send("Runtime.getHeapUsage");
    return { trial: result, profileData, packetSizes };
  } finally {
    await context.close();
  }
}

try {
  const trials = [];
  for (let round = 0; round < runs; round++) trials.push(await sample());
  const { trial, profileData, packetSizes } = await sample(true);
  trial.symbols = await symbolize(profileData, proxyOrigin);
  await writeCatalogRun(
    output,
    {
      browser: browser.version(),
      route,
      search: search === "1",
      network,
      runs,
      packets: packetSizes,
      trials,
      profile: trial,
    },
    profileData,
  );
} finally {
  await browser.close();
  wss.close();
  proxy.close();
  await server.close();
}
