import { EventEmitter, once } from "node:events";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { loadavg, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setImmediate, setTimeout } from "node:timers/promises";

import { preview } from "../../web/node_modules/vite/dist/node/index.js";
import { WebSocketServer } from "../../web/node_modules/ws/wrapper.mjs";

import config from "./catalog.config.mjs";
import { makeCatalogFixture } from "./catalog-fixture.mjs";
import {
  catalogCached,
  catalogIngest,
  catalogWire,
  launchChromium,
  loadProfilePage,
  makeProxy,
  networkOptions,
} from "./task-list.mjs";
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
const { packets, rowsByTid, workspaces } = makeCatalogFixture();
/** Each build handshakes with the protocol it was generated from. */
const hello = async (dist) => ({
  type: "server_status",
  protocol_fingerprint: (
    await readFile(resolve(dist, "../src/generated/protocol.ts"), "utf8")
  ).match(/PROTOCOL_FINGERPRINT = "([^"]+)"/)[1],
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
const route = process.env.BENCH_ROUTE ?? "/platform/frontend";
assert(
  route.startsWith("/") && !route.startsWith("//"),
  "BENCH_ROUTE must be a local path",
);
const search = process.env.BENCH_SEARCH ?? "0";
assert(search === "0" || search === "1", "BENCH_SEARCH must be 0 or 1");
const network = networkOptions();
const cpu = Number(process.env.BENCH_CPU ?? 1);
assert(Number.isFinite(cpu) && cpu >= 1, "BENCH_CPU must be at least 1");
const baselineDist = process.env.BENCH_BASELINE_DIST;
if (baselineDist)
  assert(
    existsSync(resolve(baselineDist, "index.html")),
    "missing baseline build",
  );

async function serve(dist) {
  const handshake = await hello(dist);
  const status = JSON.stringify(handshake);
  const server = await preview({
    ...config,
    build: { outDir: dist },
  });
  const upstream = new URL(
    `http://127.0.0.1:${server.httpServer.address().port}`,
  );
  const captures = { connections: [], events: new EventEmitter() };
  const proxy = await makeProxy(
    upstream,
    process.env.BENCH_RECONNECT === "1" || process.env.BENCH_WARM === "1"
      ? captures
      : undefined,
    network,
  );
  const proxyOrigin = `http://127.0.0.1:${proxy.address().port}`;
  const wss = new WebSocketServer({
    server: server.httpServer,
    path: "/_/ws",
    perMessageDeflate: { zlibDeflateOptions: { level: 1 } },
  });
  const connections = new EventEmitter();
  wss.on("connection", (socket, request) => {
    socket.on("error", (error) => console.error(error));
    const query = new URL(request.url, upstream).searchParams;
    if (query.get("feed") === "attention") {
      socket.send(
        JSON.stringify({
          type: "attention_snapshot",
          protocol_fingerprint: handshake.protocol_fingerprint,
          tasks: [],
        }),
      );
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
    socket.send(status);
    socket.send(workspaces);
    connections.emit("app", socket, Number(query.get("focus")), query);
  });
  return {
    proxyOrigin,
    connections,
    captures,
    async close() {
      wss.close();
      proxy.close();
      await server.close();
    },
  };
}

const variant = await serve(
  resolve(process.env.BENCH_VARIANT_DIST ?? "web/dist"),
);
const baseline = baselineDist ? await serve(resolve(baselineDist)) : undefined;
const browser = await launchChromium();

async function sample({ proxyOrigin, connections }, profile = false) {
  const context = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    serviceWorkers: "allow",
  });
  try {
    const page = await context.newPage();
    const cdp = await context.newCDPSession(page);
    await cdp.send("Emulation.setCPUThrottlingRate", { rate: cpu });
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
    const packetSizes = { counts: [], bytes: [] };
    const catalog = Array.from(packets(focus));
    for (const { count, payload } of catalog) {
      packetSizes.counts.push(count);
      packetSizes.bytes.push(Buffer.byteLength(payload));
    }
    assert.equal(
      packetSizes.counts.reduce((sum, count) => sum + count, 0),
      60000,
    );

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
    const trace = [];
    const traceComplete = new Promise((resolve) =>
      cdp.once("Tracing.tracingComplete", resolve),
    );
    cdp.on("Tracing.dataCollected", ({ value }) => trace.push(...value));
    await cdp.send("Tracing.start", {
      categories: "blink.user_timing,devtools.timeline",
    });
    const traceStart = await page.evaluate(() => {
      const sidebar = document.querySelector(".sidebar");
      if (sidebar) {
        const observer = new MutationObserver(() => {
          if (!sidebar.querySelector(".sidebar-item[data-tid]")) return;
          performance.mark("catalog-bench:first-row-dom");
          observer.disconnect();
        });
        observer.observe(sidebar, { childList: true, subtree: true });
      }
      const { startTime } = performance.mark("catalog-bench:start");
      return performance.timeOrigin + startTime;
    });

    assert.equal(socket.extensions, "permessage-deflate");
    const loadBefore = loadavg();
    const sentAt = performance.timeOrigin + performance.now();
    for (const { payload } of catalog) {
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
        timeOrigin: performance.timeOrigin,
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
    const loadAfter = loadavg();
    await cdp.send("Tracing.end");
    await traceComplete;
    const start = trace.find(({ name }) => name === "catalog-bench:start");
    assert(start, "missing catalog start trace mark");
    if (route !== "/") {
      const renderer = trace.filter(
        ({ pid, tid }) => pid === start.pid && tid === start.tid,
      );
      const insertion = renderer.find(
        ({ name }) => name === "catalog-bench:first-row-dom",
      );
      assert(insertion, "missing sidebar insertion trace mark");
      const paint = renderer
        .filter(({ name, ts }) => name === "Paint" && ts >= insertion.ts)
        .sort((a, b) => a.ts - b.ts)[0];
      assert(paint, "missing renderer paint after sidebar insertion");
      result.firstSidebarPaint =
        traceStart + (paint.ts - start.ts) / 1000 - sentAt;
    }
    result.sentAt = sentAt;
    result.elapsed = result.timeOrigin + result.marks[0][1] - sentAt;
    result.loadBefore = loadBefore;
    result.loadAfter = loadAfter;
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

const changedRow = (tid) => ({
  ...rowsByTid.get(tid),
  title: rowsByTid.get(tid).title + " (changed)",
  child_count: 0,
});

/** `updates` changed rows and `removals` deleted ones since `base`. */
function resume(focus, base, updates, removals) {
  const tasks = new Map();
  for (let tid = 2_000; tid < 2_000 + updates; tid++)
    tasks.set(tid, changedRow(tid));
  if (rowsByTid.has(focus)) {
    for (
      let row = rowsByTid.get(focus);
      row;
      row = rowsByTid.get(row.parent_tid)
    )
      if (!tasks.has(row.tid)) tasks.set(row.tid, { ...row, child_count: 0 });
    for (const row of rowsByTid.values())
      if (row.parent_tid === focus && !tasks.has(row.tid))
        tasks.set(row.tid, { ...row, child_count: 0 });
  }
  const deleted = Array.from(
    { length: removals },
    (_, index) => 35_000 + index,
  );
  for (const tid of deleted) tasks.delete(tid);
  return JSON.stringify({
    type: "tasks_resume",
    catalog_epoch: "synthetic",
    base_rev: base,
    catalog_rev: base + updates + removals,
    draft_images_seq: 0,
    tasks: [...tasks.values()],
    deleted,
  });
}

async function send(socket, payloads) {
  for (const payload of payloads) {
    socket.send(payload, { binary: true });
    await setImmediate();
  }
}

const resumeScenarios = [
  { name: "empty", updates: 0, removals: 0 },
  { name: "50 changed", updates: 50, removals: 0 },
  { name: "50 changed, 500 deleted", updates: 50, removals: 500 },
  { name: "forced fallback", updates: 0, removals: 0, fallback: true },
];

async function sampleReconnect({ name, updates, removals, fallback }) {
  const { connections, captures, proxyOrigin } = variant;
  captures.connections.length = 0;
  const context = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    serviceWorkers: "allow",
  });
  const errors = [];
  try {
    const page = await context.newPage();
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (message) => {
      if (message.type() === "error") errors.push(message.text().slice(0, 400));
    });
    const cdp = await context.newCDPSession(page);
    await cdp.send("Emulation.setCPUThrottlingRate", { rate: cpu });

    const admitted = () =>
      once(connections, "app", { signal: AbortSignal.timeout(90_000) });
    const [[first, focus]] = await Promise.all([
      admitted(),
      page.goto(proxyOrigin + route),
    ]);
    const list = [...packets(focus)];
    assert.equal(
      list.reduce((sum, { count }) => sum + count, 0),
      60_000,
    );
    await send(
      first,
      list.map(({ payload }) => payload),
    );
    const coldIngest = await catalogIngest(page, "list");
    const coldCapture = captures.connections.find(
      ({ kind }) => kind === "main",
    );
    const coldFrames = await catalogWire(coldCapture, captures.events);

    await page.evaluate(() => {
      for (const { name, entryType } of performance.getEntries()) {
        if (!name.startsWith("cydo:tasks-")) continue;
        if (entryType === "mark") performance.clearMarks(name);
        if (entryType === "measure") performance.clearMeasures(name);
      }
    });
    const reconnecting = admitted();
    coldCapture.close();
    const [socket, reconnectFocus, query] = await reconnecting;
    assert.equal(reconnectFocus, focus);
    assert.equal(query.get("catalog_epoch"), "synthetic");
    assert.equal(query.get("catalog_rev"), "0");

    if (fallback) {
      await send(
        socket,
        list.map(({ payload }, index) =>
          index === list.length - 1
            ? JSON.stringify({
                ...JSON.parse(payload),
                catalog_epoch: "replacement",
              })
            : payload,
        ),
      );
    } else {
      await send(socket, [resume(focus, 0, updates, removals)]);
    }
    const ingestMs = await catalogIngest(page, fallback ? "list" : "resume");
    const disconnectMs = await page.evaluate(
      () =>
        performance
          .getEntriesByName("cydo:catalog-disconnect", "measure")
          .at(-1)?.duration,
    );
    const mainCaptures = captures.connections.filter(
      ({ kind }) => kind === "main",
    );
    assert.equal(mainCaptures.length, 2);
    const frames = await catalogWire(mainCaptures[1], captures.events);
    assert.equal(frames.length, fallback ? list.length : 1);
    assert.equal(
      frames[0].message.type,
      fallback ? "tasks_list" : "tasks_resume",
    );
    assert(!errors.length, JSON.stringify(errors));
    const bytes = (frames) =>
      frames.reduce((sum, { wireBytes }) => sum + wireBytes, 0);
    return {
      scenario: name,
      cold: { ingestMs: coldIngest, wireBytes: bytes(coldFrames) },
      reconnect: { disconnectMs, ingestMs, wireBytes: bytes(frames) },
    };
  } finally {
    await context.close();
  }
}

// The journal is compacted when it reaches 64 entries, so 63 is the longest.
const JOURNAL_ENTRIES = 63;
const JOURNAL_ROWS = 10;

const catalogKey = (keyId) =>
  JSON.stringify({
    type: "catalog_key",
    key_id: keyId,
    key: Buffer.alloc(32, keyId).toString("base64"),
  });
const KEY_ID = "0123456789abcdef";

const warmScenarios = [
  { name: "cold" },
  ...(baseline ? [{ name: "cold (baseline build)" }] : []),
  { name: "empty delta", updates: 0, removals: 0 },
  { name: "50 changed", updates: 50, removals: 0 },
  { name: "50 changed, 500 deleted", updates: 50, removals: 500 },
  { name: "63-entry journal", updates: 0, removals: 0, journal: true },
  { name: "refused base", refused: true },
];

/**
 * Load the page in the browser profile `directory` and answer its socket with
 * what `scenario` says.
 */
async function loadWarm(server, directory, scenario) {
  const { connections, captures, proxyOrigin } = server;
  captures.connections.length = 0;
  const admitted = once(connections, "app", {
    signal: AbortSignal.timeout(90_000),
  });
  const loaded = await loadProfilePage(directory, proxyOrigin + route, {
    cpu,
    sessionSelector: ".sidebar-item[data-tid]",
  });
  try {
    const [socket, focus, query] = await admitted;
    const base = Number(query.get("catalog_rev"));
    const offered = query.get("catalog_key");
    const list = () => [...packets(focus)].map(({ payload }) => payload);
    // A baseline build knows no catalog key.
    const key = scenario.name === "cold (baseline build)" ? [] : [KEY_ID];
    if (scenario.updates !== undefined) {
      assert.equal(query.get("catalog_epoch"), "synthetic");
      assert.equal(offered, KEY_ID);
      const reply = resume(focus, base, scenario.updates, scenario.removals);
      // A live change arriving behind the resume, held until the cache is in.
      const live = JSON.stringify({
        type: "task_updated",
        task: changedRow(3_000),
        catalog_rev: JSON.parse(reply).catalog_rev + 1,
        draft_images_seq: 0,
      });
      await send(socket, [
        catalogKey(KEY_ID),
        reply,
        ...(scenario.quiet ? [] : [live]),
      ]);
    } else if (scenario.refused) {
      assert.equal(offered, KEY_ID);
      await send(socket, [
        catalogKey("fedcba9876543210"),
        ...list().map((payload) =>
          payload.replace(
            '"catalog_epoch":"synthetic"',
            '"catalog_epoch":"replacement"',
          ),
        ),
      ]);
    } else {
      assert.equal(offered, null);
      await send(socket, [...key.map(catalogKey), ...list()]);
    }
    return { loaded, socket };
  } catch (error) {
    await loaded.context.close();
    throw error;
  }
}

/** Fill the journal one append at a time, as hiding the page does. */
async function fillJournal(loaded, socket) {
  const { page } = loaded;
  await page.evaluate(() => {
    Object.defineProperty(document, "hidden", { get: () => true });
  });
  let received = 0;
  const client = await page.context().newCDPSession(page);
  await client.send("Network.enable");
  client.on("Network.webSocketFrameReceived", () => received++);
  for (let entry = 0; entry < JOURNAL_ENTRIES; entry++) {
    const before = received;
    await send(
      socket,
      Array.from({ length: JOURNAL_ROWS }, (_, index) => {
        const rev = entry * JOURNAL_ROWS + index + 1;
        return JSON.stringify({
          type: "task_updated",
          task: changedRow(4_000 + rev),
          catalog_rev: rev,
          draft_images_seq: 0,
        });
      }),
    );
    while (received < before + JOURNAL_ROWS) await setTimeout(10);
    await page.evaluate(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await catalogCached(page, (entry + 1) * JOURNAL_ROWS);
  }
  // A compaction would fold the entries into a later snapshot.
  const manifest = await catalogCached(page, JOURNAL_ENTRIES * JOURNAL_ROWS);
  assert.equal(manifest.journalEntries, JOURNAL_ENTRIES);
  assert.equal(manifest.snapshotRev, 0);
}

async function measureWarm() {
  const scratch = await mkdtemp(join(tmpdir(), "cydo-catalog-bench-"));
  try {
    // A snapshot alone, and one with a full journal behind it.
    const snapshot = join(scratch, "snapshot");
    const seeded = await loadWarm(variant, snapshot, { name: "cold" });
    await catalogCached(seeded.loaded.page, 0);
    await seeded.loaded.context.close();
    const journal = join(scratch, "journal");
    await cp(snapshot, journal, { recursive: true });
    const filling = await loadWarm(variant, journal, {
      updates: 0,
      removals: 0,
      quiet: true,
    });
    await filling.loaded.metrics();
    await fillJournal(filling.loaded, filling.socket);
    await filling.loaded.context.close();

    const trials = [];
    for (let round = 0; round < runs; round++) {
      const order =
        round % 2 ? [...warmScenarios].reverse() : [...warmScenarios];
      for (const scenario of order) {
        const directory = join(scratch, "trial");
        const cold = scenario.name.startsWith("cold");
        if (!cold)
          await cp(scenario.journal ? journal : snapshot, directory, {
            recursive: true,
          });
        const server =
          scenario.name === "cold (baseline build)" ? baseline : variant;
        const loadBefore = loadavg();
        const { loaded } = await loadWarm(server, directory, scenario);
        let metrics;
        try {
          metrics = await loaded.metrics();
          const main = server.captures.connections.find(
            ({ kind }) => kind === "main",
          );
          metrics.wireBytes = (
            await catalogWire(main, server.captures.events)
          ).reduce((sum, { wireBytes }) => sum + wireBytes, 0);
          assert(!loaded.errors.length, JSON.stringify(loaded.errors));
        } finally {
          await loaded.context.close();
        }
        await rm(directory, { recursive: true, force: true });
        assert.equal(
          metrics.reply,
          scenario.updates === undefined ? "tasks_list" : "tasks_resume",
        );
        delete metrics.sessionPaintMs;
        trials.push({
          round: round + 1,
          scenario: scenario.name,
          loadBefore,
          ...metrics,
        });
        process.stdout.write(JSON.stringify(trials.at(-1)) + "\n");
      }
    }
    await mkdir(output, { recursive: true });
    await writeFile(
      resolve(output, "warm.json"),
      JSON.stringify({ route, network, cpu, runs, trials }, null, 2) + "\n",
    );
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}

try {
  if (process.env.BENCH_WARM === "1") {
    assert(runs > 0, "warm benchmark requires a timed round");
    await measureWarm();
  } else if (process.env.BENCH_RECONNECT === "1") {
    assert(!baseline, "reconnect pairs each scenario with its cold load");
    assert(runs > 0, "reconnect benchmark requires a timed round");
    const trials = [];
    for (let round = 0; round < runs; round++)
      for (const scenario of resumeScenarios) {
        const trial = await sampleReconnect(scenario);
        trials.push({ round: round + 1, ...trial });
        process.stdout.write(JSON.stringify(trials.at(-1)) + "\n");
      }
    await mkdir(output, { recursive: true });
    await writeFile(
      resolve(output, "reconnect.json"),
      JSON.stringify(
        { browser: browser.version(), route, network, cpu, runs, trials },
        null,
        2,
      ) + "\n",
    );
  } else {
    const trials = [];
    const baselineTrials = [];
    for (let round = 0; round < runs; round++) {
      if (baseline && round % 2 === 0)
        baselineTrials.push(await sample(baseline));
      trials.push(await sample(variant));
      if (baseline && round % 2 !== 0)
        baselineTrials.push(await sample(baseline));
    }
    const { trial, profileData, packetSizes } = await sample(variant, true);
    trial.symbols = await symbolize(profileData, variant.proxyOrigin);
    await writeCatalogRun(
      output,
      {
        browser: browser.version(),
        route,
        search: search === "1",
        network,
        cpu,
        ...(baseline && { baselineDist, baselineTrials }),
        runs,
        packets: packetSizes,
        trials,
        profile: trial,
      },
      profileData,
    );
  }
} finally {
  await browser.close();
  await Promise.all([variant.close(), baseline?.close()]);
}
