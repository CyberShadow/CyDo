import { EventEmitter, once } from "node:events";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { loadavg } from "node:os";
import { resolve } from "node:path";
import { setImmediate } from "node:timers/promises";

import { preview } from "../../web/node_modules/vite/dist/node/index.js";
import { WebSocketServer } from "../../web/node_modules/ws/wrapper.mjs";

import config from "./catalog.config.mjs";
import { makeCatalogFixture } from "./catalog-fixture.mjs";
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

const { packets, rowsByTid, workspaces } = makeCatalogFixture();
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
  const server = await preview({
    ...config,
    build: { outDir: dist },
  });
  const upstream = new URL(
    `http://127.0.0.1:${server.httpServer.address().port}`,
  );
  const proxy = await makeProxy(upstream, undefined, network);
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
  return {
    proxyOrigin,
    connections,
    async close() {
      wss.close();
      proxy.close();
      await server.close();
    },
  };
}

const variant = await serve(resolve("web/dist"));
const baseline = baselineDist ? await serve(resolve(baselineDist)) : undefined;
const browser = await launchChromium();

async function sample({ proxyOrigin, connections }, profile = false) {
  const context = await browser.newContext({
    viewport: { width: 1440, height: 900 },
    serviceWorkers: "block",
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

try {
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
} finally {
  await browser.close();
  await Promise.all([variant.close(), baseline?.close()]);
}
