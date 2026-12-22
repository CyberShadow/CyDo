/** Measure an instrumented CyDo backend with an isolated, fresh Chromium context. */
import assert from "node:assert/strict";
import { EventEmitter, once } from "node:events";
import http from "node:http";
import net from "node:net";
import { cp, mkdtemp, open, rm } from "node:fs/promises";
import { loadavg, tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { constants, createDeflateRaw, createInflateRaw } from "node:zlib";

const launchOptions = () => ({
  executablePath: process.env.BENCH_CHROMIUM || undefined,
  args: [
    "--disable-background-networking",
    "--no-proxy-server",
    "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
  ],
});

async function loadChromium() {
  const { chromium } = await import(
    pathToFileURL(join(process.env.CYDO_PLAYWRIGHT_CORE, "index.mjs"))
  );
  return chromium;
}

export async function launchChromium() {
  return (await loadChromium()).launch(launchOptions());
}

/** A browser whose IndexedDB lives in `directory` and survives it. */
export async function launchChromiumProfile(directory, options) {
  return (await loadChromium()).launchPersistentContext(directory, {
    ...launchOptions(),
    ...options,
  });
}

function networkOption(name, unit) {
  const value = process.env[name];
  if (value === undefined) return 0;
  const match = value.match(new RegExp(String.raw`^(\d+(?:\.\d+)?)${unit}$`));
  const amount = match?.[0] === value ? Number(match[1]) : NaN;
  assert(Number.isFinite(amount) && amount > 0, `expected ${name} in ${unit}`);
  return amount;
}

function forward(input, output, rate, latency, record, prefix) {
  if (!rate && !latency) {
    if (prefix) output.write(prefix);
    if (record) input.on("data", record);
    input.pipe(output);
    return;
  }

  const inFlight = [];
  let serializedAt = performance.now();
  let timer;
  let ended = false;
  let blocked = false;
  const serializationLookaheadMs = 16;

  function pump() {
    clearTimeout(timer);
    if (output.destroyed) return;
    while (
      !blocked &&
      inFlight.length &&
      inFlight[0].deliverAt <= performance.now()
    ) {
      const { bytes } = inFlight.shift();
      record?.(bytes);
      blocked = !output.write(bytes);
    }
    const now = performance.now();
    // Bound the bytes waiting to serialize. Bytes already on the link remain
    // in flight for the entire one-way delay, independent of this limit.
    const resumeAt = serializedAt - serializationLookaheadMs;
    if (blocked) input.pause();
    else if (!ended && resumeAt <= now) input.resume();

    if (ended && !inFlight.length) {
      output.end();
      return;
    }
    if (!blocked) {
      const deliverAt = inFlight[0]?.deliverAt ?? Infinity;
      const next = Math.min(
        deliverAt,
        !ended && resumeAt > now ? resumeAt : Infinity,
      );
      if (Number.isFinite(next))
        timer = setTimeout(pump, Math.max(0, next - now));
    }
  }

  function enqueue(bytes) {
    const now = performance.now();
    serializedAt =
      Math.max(now, serializedAt) + (rate ? bytes.length / rate : 0);
    inFlight.push({ bytes, deliverAt: serializedAt + latency });
    if (rate || blocked) input.pause();
    pump();
  }

  output.on("drain", () => {
    blocked = false;
    pump();
  });
  output.once("close", () => {
    clearTimeout(timer);
    input.off("data", enqueue);
  });
  input.once("end", () => {
    ended = true;
    pump();
  });
  if (prefix) enqueue(Buffer.from(prefix));
  input.on("data", enqueue);
}

export function networkOptions() {
  const rate = networkOption("BENCH_BANDWIDTH", "mbit") * 125;
  assert(Number.isFinite(rate), "expected a finite BENCH_BANDWIDTH in mbit");
  const latency = networkOption("BENCH_RTT", "ms") / 2;
  return { rate, latency };
}

export async function makeProxy(
  upstream,
  captures,
  { rate, latency } = networkOptions(),
) {
  const proxy = http.createServer((request, response) => {
    const forwarded = http.request(
      upstream,
      {
        path: request.url,
        method: request.method,
        headers: request.headers,
      },
      (reply) => {
        response.writeHead(reply.statusCode, reply.headers);
        reply.pipe(response);
      },
    );
    forwarded.on("error", () => response.destroy());
    request.pipe(forwarded);
  });
  proxy.on("upgrade", (request, browser, head) => {
    const server = net.connect(Number(upstream.port), upstream.hostname);
    const chunks = [];
    const url = new URL(request.url, upstream);
    const kind =
      url.searchParams.get("feed") === "attention" ? "notifications" : "main";
    captures?.connections.push({
      kind,
      focus: url.searchParams.get("focus"),
      close: () => browser.destroy(),
      chunks,
      offeredExtensions: request.headers["sec-websocket-extensions"] ?? "",
    });
    captures?.events.emit("progress");
    let offset = 0;
    const record =
      captures &&
      ((bytes) => {
        offset += bytes.length;
        chunks.push({
          bytes,
          offset,
          time: performance.timeOrigin + performance.now(),
        });
        captures.events.emit("progress");
      });
    const headers = request.rawHeaders;
    let handshake = `${request.method} ${request.url} HTTP/${request.httpVersion}\r\n`;
    for (let i = 0; i < headers.length; i += 2)
      handshake += `${headers[i]}: ${headers[i + 1]}\r\n`;
    if (head.length) browser.unshift(head);
    forward(browser, server, rate, latency, undefined, handshake + "\r\n");
    forward(server, browser, rate, latency, record);
    browser.on("close", () => server.destroy());
    server.on("close", () => {
      if (!server.readableEnded) browser.destroy();
    });
    browser.on("error", () => server.destroy());
    server.on("error", () => browser.destroy());
  });
  proxy.listen(0, "127.0.0.1");
  await once(proxy, "listening");
  return proxy;
}

function syncFlush(stream) {
  return new Promise((resolve, reject) => {
    stream.once("error", reject);
    stream.flush(constants.Z_SYNC_FLUSH, () => {
      stream.removeListener("error", reject);
      resolve();
    });
  });
}

async function unpack({ chunks, kind }, estimateDeflate, events, signal) {
  const attention = kind === "notifications";
  const label = attention ? "notification worker" : "application";
  const terminal = attention ? "attention_snapshot" : "catalog completion";
  async function waitForProgress() {
    try {
      await once(events, "progress", { signal });
    } catch (error) {
      throw new Error(
        `Incomplete ${label} WebSocket capture: missing ${terminal}`,
        { cause: error },
      );
    }
  }

  let bytes = Buffer.alloc(0);
  let copied = 0;
  let cursor = 0;
  let complete = false;
  async function ensure(end) {
    if (end <= bytes.length) return true;
    while ((chunks.at(-1)?.offset ?? 0) < end) {
      if (complete) return false;
      await waitForProgress();
    }
    bytes = Buffer.concat([
      bytes,
      ...chunks.slice(copied).map((chunk) => chunk.bytes),
    ]);
    copied = chunks.length;
    return true;
  }

  while (cursor === 0) {
    await ensure(bytes.length + 1);
    cursor = bytes.indexOf("\r\n\r\n") + 4;
    if (cursor === 3) cursor = 0;
  }
  assert(bytes.subarray(0, 12).toString().startsWith("HTTP/1.1 101"));
  const headers = bytes.subarray(0, cursor).toString();
  const extensions =
    headers.match(/^sec-websocket-extensions: *(.*)\r?$/im)?.[1]?.trim() ?? "";
  const inflater = createInflateRaw();
  // Model ae's default level, 15-bit window and context takeover using the
  // exact captured JSON bytes. Work happens after browser timing and heap reads.
  const estimator = estimateDeflate ? createDeflateRaw() : null;
  let estimatedPayloadBytes = 0;
  estimator?.on("data", (chunk) => {
    estimatedPayloadBytes += chunk.length;
  });
  let inflated = [];
  inflater.on("data", (chunk) => inflated.push(chunk));
  const messages = [];
  let parts = [];
  let compressed,
    start,
    chunkIndex = 0;
  try {
    while (await ensure(cursor + 2)) {
      const flags = bytes[cursor];
      const opcode = flags & 15;
      assert(!(bytes[cursor + 1] & 128), "server frames must be unmasked");
      const shortLength = bytes[cursor + 1];
      const headerSize = shortLength === 126 ? 4 : shortLength === 127 ? 10 : 2;
      if (!(await ensure(cursor + headerSize))) break;
      const length =
        headerSize === 2
          ? shortLength
          : headerSize === 4
            ? bytes.readUInt16BE(cursor + 2)
            : Number(bytes.readBigUInt64BE(cursor + 2));
      const end = cursor + headerSize + length;
      if (!(await ensure(end))) break;
      if (opcode < 8) {
        if (opcode !== 0) {
          compressed = Boolean(flags & 64);
          start = cursor;
        }
        parts.push({
          payload: bytes.subarray(cursor + headerSize, end),
          headerSize,
        });
        if (flags & 128) {
          let payload = Buffer.concat(parts.map((part) => part.payload));
          if (compressed) {
            assert(extensions.includes("permessage-deflate"));
            if (extensions.includes("server_no_context_takeover"))
              inflater.reset();
            inflated = [];
            inflater.write(payload);
            inflater.write(Buffer.from([0, 0, 255, 255]));
            await syncFlush(inflater);
            payload = Buffer.concat(inflated);
          }
          while (chunks[chunkIndex].offset < start + 1) chunkIndex++;
          const first = chunks[chunkIndex].time;
          while (chunks[chunkIndex].offset < end) chunkIndex++;
          let estimatedDeflateWireBytes;
          if (estimator) {
            estimatedPayloadBytes = 0;
            estimator.write(payload);
            await syncFlush(estimator);
            const size = estimatedPayloadBytes - 4; // Strip the sync flush trailer.
            estimatedDeflateWireBytes =
              size + (size < 126 ? 2 : size < 65_536 ? 4 : 10);
          }
          const message = JSON.parse(payload.toString());
          if (
            attention
              ? message.type === "attention_snapshot"
              : message.type === "tasks_resume" ||
                (message.type === "tasks_list" && message.complete === true)
          )
            complete = true;
          messages.push({
            message,
            compressed,
            rawBytes: payload.length,
            estimatedDeflateWireBytes,
            wireBytes: parts.reduce(
              (sum, part) => sum + part.headerSize + part.payload.length,
              0,
            ),
            first,
            last: chunks[chunkIndex].time,
          });
          parts = [];
        }
      }
      cursor = end;
    }
  } finally {
    inflater.destroy();
    estimator?.destroy();
  }
  return { extensions, messages };
}

export async function catalogWire(capture, events) {
  const { messages } = await unpack(
    capture,
    false,
    events,
    AbortSignal.timeout(90_000),
  );
  return messages.filter(
    ({ message }) =>
      message.type === "tasks_list" || message.type === "tasks_resume",
  );
}

export async function catalogIngest(page, kind) {
  const name = `cydo:tasks-${kind}`;
  await page.waitForFunction(
    (name) => performance.getEntriesByName(name + ":complete", "mark").length,
    name,
    { timeout: 90_000 },
  );
  return page.evaluate(
    (name) =>
      performance
        .getEntriesByName(name + ":ingest", "measure")
        .reduce((ms, { duration }) => ms + duration, 0),
    name,
  );
}

const phases = ["decode", "parse", "ingest"];

export function validateTaskListTimings(packetCount, completeMarks, spans) {
  assert(
    Number.isSafeInteger(packetCount) && packetCount > 0,
    "invalid tasks_list packet count",
  );
  const starts = { decode: [], parse: [], ingest: [] };
  const totals = { decode: 0, parse: 0, ingest: 0 };
  assert(Array.isArray(spans), "invalid tasks_list spans");
  let previous = 0;
  for (const span of spans) {
    assert(Array.isArray(span) && span.length === 3, "invalid tasks_list span");
    const [phase, start, duration] = span;
    assert(
      typeof phase === "string" && Object.hasOwn(starts, phase),
      "unknown tasks_list phase",
    );
    assert(
      Number.isFinite(start) &&
        start >= 0 &&
        Number.isFinite(duration) &&
        duration >= 0 &&
        Number.isFinite(start + duration),
      `invalid tasks_list ${phase} timing`,
    );
    assert(start >= previous, "tasks_list spans must be sorted by start time");
    starts[phase].push(start);
    totals[phase] += duration;
    previous = start;
  }
  for (const phase of phases) {
    assert(
      Number.isFinite(totals[phase]),
      `invalid total tasks_list ${phase} duration`,
    );
    assert.equal(
      starts[phase].length,
      packetCount,
      `expected one tasks_list ${phase} measure per packet`,
    );
  }
  for (let index = 0; index < packetCount; index++) {
    assert(
      starts.decode[index] <= starts.parse[index] &&
        starts.parse[index] <= starts.ingest[index],
      `tasks_list packet ${index} must decode, parse, then ingest`,
    );
  }
  assert(
    Array.isArray(completeMarks) &&
      completeMarks.length === 1 &&
      Number.isFinite(completeMarks[0]) &&
      completeMarks[0] >= starts.ingest.at(-1),
    "expected one tasks_list completion mark at or after the last ingest start",
  );
}

export function validateHeap(heap) {
  for (const field of ["usedSize", "totalSize", "backingStorageSize"]) {
    assert(
      Number.isSafeInteger(heap[field]) && heap[field] >= 0,
      `missing or invalid heap ${field}`,
    );
  }
}

function validateServerPackets(runLog, buckets) {
  const pattern =
    /draft-connection event=open conn=\d+ build=(\S+)|task-list-bootstrap packet=(\d+) rows=(\d+) build_us=(\d+) json_us=(\d+) bytes=(\d+)/g;
  const serverPackets = [];
  let accepted = false;
  for (const [, build, packet, rows, buildUs, jsonUs, bytes] of runLog.matchAll(
    pattern,
  )) {
    if (build !== undefined) {
      assert(!accepted && build !== "-", "unexpected server connection log");
      accepted = true;
      continue;
    }
    assert(accepted, "server packet logged without a connection");
    const entry = {
      packet: Number(packet),
      rows: Number(rows),
      buildUs: Number(buildUs),
      jsonUs: Number(jsonUs),
      bytes: Number(bytes),
    };
    const index = serverPackets.length;
    const bucket = buckets[index];
    assert(
      bucket &&
        entry.packet === index &&
        entry.rows === bucket.count &&
        entry.bytes === bucket.rawBytes &&
        Number.isSafeInteger(entry.buildUs) &&
        Number.isSafeInteger(entry.jsonUs),
      `mismatched application server packet log at index ${index}`,
    );
    serverPackets.push(entry);
  }
  assert.equal(
    serverPackets.length,
    buckets.length,
    "missing server packet log",
  );
  return serverPackets;
}

function summarizeWire(
  capture,
  origin,
  estimateDeflate,
  kind,
  focus,
  attentionTids,
) {
  const historyEnds = [];
  const types = Object.create(null);
  const buckets = [];
  const fields = Object.create(null);
  let entries = 0;
  for (const {
    message,
    compressed,
    rawBytes,
    wireBytes,
    estimatedDeflateWireBytes,
    first,
    last,
  } of capture.messages) {
    const type = message.type ?? (message.event ? "agent_event" : "(untyped)");
    const aggregate = (types[type] ??= {
      messages: 0,
      rawBytes: 0,
      wireBytes: 0,
    });
    aggregate.messages++;
    aggregate.rawBytes += rawBytes;
    aggregate.wireBytes += wireBytes;
    if (estimatedDeflateWireBytes !== undefined)
      aggregate.estimatedDeflateWireBytes =
        (aggregate.estimatedDeflateWireBytes ?? 0) + estimatedDeflateWireBytes;
    if (type === "task_history_end")
      historyEnds.push({
        tid: message.tid,
        firstMs: first - origin,
        lastMs: last - origin,
        catalogPacketsBefore: buckets.length,
      });
    if (type !== "tasks_list") continue;
    assert(
      typeof message.complete === "boolean" &&
        Array.isArray(message.tasks) &&
        Number.isSafeInteger(rawBytes) &&
        rawBytes > 0 &&
        Number.isSafeInteger(wireBytes) &&
        wireBytes > 0 &&
        Number.isFinite(first) &&
        Number.isFinite(last) &&
        last >= first &&
        (!estimateDeflate ||
          (Number.isSafeInteger(estimatedDeflateWireBytes) &&
            estimatedDeflateWireBytes > 0)),
      "missing or invalid tasks_list packet measurements",
    );
    buckets.push({
      count: message.tasks.length,
      complete: message.complete,
      compressed,
      rawBytes,
      wireBytes,
      estimatedDeflateWireBytes,
      firstMs: first - origin,
      lastMs: last - origin,
      transferMs: last - first,
    });
    entries += message.tasks.length;
    for (const task of message.tasks) {
      fields["(entry punctuation)"] =
        (fields["(entry punctuation)"] ?? 0) +
        2 +
        Math.max(0, Object.keys(task).length - 1);
      for (const [field, value] of Object.entries(task)) {
        const totals = (fields[field] ??= { bytes: 0, emptyValueBytes: 0 });
        const valueBytes = Buffer.byteLength(JSON.stringify(value));
        totals.bytes +=
          Buffer.byteLength(JSON.stringify(field)) + 1 + valueBytes;
        if (value === null || typeof value === "boolean" || value === "")
          totals.emptyValueBytes += valueBytes;
      }
    }
  }
  let attentionSnapshot;
  if (kind === "notifications") {
    assert(capture.messages.length >= 1, "missing attention snapshot");
    const [snapshot, ...updates] = capture.messages;
    assert.equal(snapshot.message.type, "attention_snapshot");
    assert(
      Array.isArray(snapshot.message.tasks),
      "missing attention snapshot tasks",
    );
    const { tasks } = snapshot.message;
    assert(
      tasks.every(({ tid }) => attentionTids.has(tid)),
      "attention snapshot contains a task outside the catalog's attention set",
    );
    const budget = 256 + 1024 * tasks.length;
    assert(
      snapshot.wireBytes <= budget,
      `attention snapshot exceeds wire budget: ${snapshot.wireBytes} > ${budget} bytes`,
    );
    for (const { message } of updates) {
      assert.equal(
        message.type,
        "task_attention",
        `unexpected notification worker frame: ${message.type}`,
      );
      assert(
        Number.isSafeInteger(message.tid) &&
          typeof message.needsAttention === "boolean",
        "invalid task_attention frame",
      );
    }
    attentionSnapshot = {
      tasks: tasks.length,
      rawBytes: snapshot.rawBytes,
      wireBytes: snapshot.wireBytes,
    };
  }
  if (focus !== null) {
    const first = capture.messages.find(
      ({ message }) => message.type === "tasks_list",
    );
    assert(
      first?.message.tasks.some(({ tid }) => String(tid) === focus),
      "focused task missing from the first catalog packet",
    );
  }
  const compactEntryBytes = Object.values(fields).reduce(
    (sum, value) => sum + (value.bytes ?? value),
    0,
  );
  assert(
    kind === "notifications" ||
      (buckets.length &&
        buckets.every(
          ({ complete }, index) => complete === (index === buckets.length - 1),
        )),
    "expected exactly one final tasks_list packet",
  );
  return {
    extensions: capture.extensions,
    ...(attentionSnapshot ? { attentionSnapshot } : {}),
    types,
    buckets,
    historyEnds,
    entries,
    compactEntryBytes,
    fields,
  };
}

export function observeDom({ sessionSelector }) {
  const points = {};
  window.cydoBenchDom = points;
  const selectors = {
    sidebar: ".sidebar",
    firstTaskRow: ".sidebar-item[data-tid]",
    session: sessionSelector,
  };
  const observer = new MutationObserver(() => {
    for (const [key, selector] of Object.entries(selectors)) {
      if (key in points) continue;
      const match = document.querySelector(selector);
      if (!match) continue;
      points[key] = { domMs: performance.now() };
      // The next callback after one rendering opportunity is a paint proxy.
      requestAnimationFrame(() =>
        requestAnimationFrame(() => {
          points[key].afterFrameMs = performance.now();
        }),
      );
    }
    if (Object.keys(points).length === Object.keys(selectors).length)
      observer.disconnect();
  });
  observer.observe(document, { childList: true, subtree: true });
}

/** Mark two frames after the catalog completes, as a paint proxy. */
function observeCompletePaint() {
  new PerformanceObserver((list) => {
    for (const { name } of list.getEntries()) {
      if (!/^cydo:tasks-(list|resume):complete$/.test(name)) continue;
      requestAnimationFrame(() =>
        requestAnimationFrame(() => {
          window.cydoBenchPainted = performance.now();
        }),
      );
    }
  }).observe({ type: "mark" });
}

/**
 * Load `url` in a browser profile and time it from navigation. The HTTP cache
 * is off, so a seeded profile differs from an empty one only in its database.
 */
export async function loadProfilePage(
  directory,
  url,
  { cpu, sessionSelector, ready = () => {} },
) {
  const context = await launchChromiumProfile(directory, {
    viewport: { width: 1440, height: 900 },
    serviceWorkers: "allow",
  });
  try {
    await context.addInitScript(observeDom, { sessionSelector });
    await context.addInitScript(observeCompletePaint);
    const page = context.pages()[0] ?? (await context.newPage());
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("console", (message) => {
      if (message.type() === "error") errors.push(message.text().slice(0, 400));
    });
    const cdp = await context.newCDPSession(page);
    await cdp.send("Network.enable");
    await cdp.send("Network.setCacheDisabled", { cacheDisabled: true });
    await cdp.send("Emulation.setCPUThrottlingRate", { rate: cpu });
    await ready(page);
    await page.goto(url, { waitUntil: "commit", timeout: 90_000 });
    return {
      context,
      page,
      errors,
      async metrics() {
        await page.waitForFunction(
          () =>
            window.cydoBenchPainted !== undefined &&
            window.cydoBenchDom.firstTaskRow?.afterFrameMs !== undefined,
          null,
          { timeout: 180_000 },
        );
        // The cache read can end after a full list that did not need it.
        await until(page, () =>
          page.evaluate(
            async () =>
              performance.getEntriesByName("cydo:catalog-cache:read").length >
                0 ||
              // A build without the cache never opens its database.
              !(await indexedDB.databases()).some(
                ({ name }) => name === "cydo-catalog",
              ),
          ),
        );
        return page.evaluate(() => {
          const entries = (name) => performance.getEntriesByName(name);
          const total = (name) =>
            entries(name).length
              ? entries(name).reduce((ms, { duration }) => ms + duration, 0)
              : undefined;
          const kind = entries("cydo:tasks-resume:complete").length
            ? "resume"
            : "list";
          return {
            reply: `tasks_${kind}`,
            cacheReadMs: total("cydo:catalog-cache:read"),
            rootsMs: total("cydo:catalog-cache:roots"),
            decodeMs: total("cydo:catalog-cache:decode"),
            heldMs: total("cydo:catalog-cache:held"),
            ingestMs: total(`cydo:tasks-${kind}:ingest`),
            firstRowPaintMs: window.cydoBenchDom.firstTaskRow.afterFrameMs,
            sessionPaintMs: window.cydoBenchDom.session?.afterFrameMs,
            completeMs: entries(`cydo:tasks-${kind}:complete`)[0].startTime,
            completePaintMs: window.cydoBenchPainted,
          };
        });
      },
    };
  } catch (error) {
    await context.close();
    throw error;
  }
}

// page.waitForFunction cannot poll a predicate that returns a promise: the
// promise itself is truthy.
async function until(page, check) {
  const deadline = Date.now() + 180_000;
  for (;;) {
    const result = await check();
    if (result) return result;
    assert(Date.now() < deadline, "timed out waiting for the browser cache");
    await page.waitForTimeout(100);
  }
}

/** Wait until the page has stored its catalog cache at `rev`. */
export async function catalogCached(page, rev) {
  return until(page, () =>
    page.evaluate(
      (rev) =>
        new Promise((resolve) => {
          const request = indexedDB.open("cydo-catalog");
          request.onerror = () => resolve(false);
          request.onsuccess = () => {
            const db = request.result;
            if (!db.objectStoreNames.contains("manifest")) {
              db.close();
              resolve(false);
              return;
            }
            const get = db
              .transaction("manifest")
              .objectStore("manifest")
              .get("manifest");
            get.onsuccess = () => {
              db.close();
              resolve(get.result?.rev === rev && get.result);
            };
          };
        }),
      rev,
    ),
  );
}

function summarizeTrace(events, processed) {
  const marks = events.filter(
    (event) => event.name === "cydo:tasks-list:complete",
  );
  assert(marks.length === 1, "expected one trace completion mark");
  const { pid, tid, ts } = marks[0];
  assert(Number.isFinite(ts), "missing trace completion timestamp");
  const start = ts - processed * 1000;
  const settled = events.find((event) => event.name === "cydo-bench:settled");
  assert(Number.isFinite(settled?.ts), "missing trace settlement timestamp");
  const renderer = events.filter(
    (event) =>
      event.pid === pid &&
      event.tid === tid &&
      event.ph === "X" &&
      event.ts < settled.ts &&
      event.ts + event.dur > start,
  );
  const total = (names, end) =>
    renderer
      .filter((event) => names.includes(event.name) && event.ts < end)
      .reduce(
        (sum, event) =>
          sum +
          (Math.min(event.ts + event.dur, end) - Math.max(event.ts, start)) /
            1000,
        0,
      );
  const names = new Set(renderer.map((event) => event.name));
  const scheduler = [
    "RunTask",
    "ThreadControllerImpl::RunTask",
    "ThreadPool_RunTask",
  ].find((name) => names.has(name));
  assert(
    scheduler,
    `missing renderer scheduler events: ${Array.from(names).join(", ")}`,
  );
  assert(names.has("Paint"), "missing renderer paint events");
  assert(
    names.has("UpdateLayoutTree") || names.has("Layout"),
    "missing renderer layout events",
  );
  const tasks = renderer.filter((event) => event.name === scheduler);
  return {
    mainThreadBusyThroughProcessedMs: total([scheduler], ts),
    mainThreadBusyThroughSettleMs: total([scheduler], settled.ts),
    mainThreadBusyAfterProcessedMs:
      total([scheduler], settled.ts) - total([scheduler], ts),
    rendererStyleLayoutThroughSettleMs: total(
      ["UpdateLayoutTree", "Layout"],
      settled.ts,
    ),
    rendererPaintThroughSettleMs: total(["Paint"], settled.ts),
    longMainThreadTasksThroughProcessed: tasks.filter(
      (event) => event.ts < ts && event.dur >= 50_000,
    ).length,
  };
}

/**
 * Pair a cold load in an empty browser profile with a warm load in a copy of a
 * seeded one. Seeding also primes the server, so neither pays for that.
 */
async function measureWarmCache(url, captures, { runs, sessionSelector, cpu }) {
  const scratch = await mkdtemp(join(tmpdir(), "cydo-warm-bench-"));
  const seed = join(scratch, "seed");
  const load = async (directory, ready) => {
    captures.connections.length = 0;
    const loaded = await loadProfilePage(directory, url, {
      cpu,
      sessionSelector,
      ready,
    });
    try {
      const metrics = await loaded.metrics();
      await loaded.page.waitForFunction(
        () => window.cydoBenchDom.session?.afterFrameMs !== undefined,
        null,
        { timeout: 90_000 },
      );
      metrics.sessionPaintMs = await loaded.page.evaluate(
        () => window.cydoBenchDom.session.afterFrameMs,
      );
      const main = captures.connections.find(({ kind }) => kind === "main");
      metrics.wireBytes = (await catalogWire(main, captures.events)).reduce(
        (sum, { wireBytes }) => sum + wireBytes,
        0,
      );
      assert(!loaded.errors.length, JSON.stringify(loaded.errors));
      return { loaded, metrics };
    } catch (error) {
      await loaded.context.close();
      throw error;
    }
  };
  try {
    let revision;
    const { loaded } = await load(seed, (page) =>
      page.on("websocket", (socket) =>
        socket.on("framereceived", ({ payload }) => {
          const message = JSON.parse(payload.toString());
          if (message.type === "tasks_list" && message.complete)
            revision = message.catalog_rev;
        }),
      ),
    );
    await catalogCached(loaded.page, revision);
    await loaded.context.close();
    for (let run = 1; run <= runs; run++) {
      const order = run % 2 ? ["cold", "warm"] : ["warm", "cold"];
      for (const scenario of order) {
        const directory = join(scratch, `${scenario}-${run}`);
        if (scenario === "warm") await cp(seed, directory, { recursive: true });
        const loadBefore = loadavg();
        const { loaded, metrics } = await load(directory);
        await loaded.context.close();
        await rm(directory, { recursive: true, force: true });
        assert.equal(
          metrics.reply,
          scenario === "warm" ? "tasks_resume" : "tasks_list",
        );
        process.stdout.write(
          JSON.stringify({ run, scenario, cpu, loadBefore, ...metrics }) + "\n",
        );
      }
    }
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}

async function main() {
  const [target, route, iterations = "5"] = process.argv.slice(2);
  assert(
    target && route?.startsWith("/"),
    "usage: task-list.mjs http://127.0.0.1:PORT /task/TID [runs]",
  );
  const upstream = new URL(target);
  assert(
    upstream.protocol === "http:" &&
      upstream.hostname === "127.0.0.1" &&
      upstream.port,
  );
  assert(Number.isSafeInteger(Number(iterations)) && Number(iterations) > 0);
  const { BENCH_SERVER_LOG: serverLog } = process.env;
  assert(serverLog, "Set BENCH_SERVER_LOG to the isolated server log path");
  const reconnect = process.env.BENCH_RECONNECT === "1";
  const sessionSelector =
    process.env.BENCH_SESSION_SELECTOR ??
    ".session-body:not(:has(.session-loading))";
  const captures = { connections: [], events: new EventEmitter() };
  const proxy = await makeProxy(upstream, captures);
  const url = `http://127.0.0.1:${proxy.address().port}${route}`;
  if (process.env.BENCH_WARM_CACHE === "1") {
    try {
      await measureWarmCache(url, captures, {
        runs: Number(iterations),
        sessionSelector,
        cpu: Number(process.env.BENCH_CPU ?? 1),
      });
    } finally {
      proxy.close();
    }
    return;
  }
  const browser = await launchChromium();
  const log = await open(serverLog);
  const lines = [];
  try {
    if (process.env.BENCH_WARM_FOCUS === "1") {
      const tid = /^\/task\/([1-9]\d*)$/.exec(route)?.[1];
      assert(tid, "BENCH_WARM_FOCUS requires /task/TID");
      const context = await browser.newContext({ serviceWorkers: "allow" });
      try {
        const page = await context.newPage();
        const historyEnd = page
          .waitForEvent("websocket", {
            predicate: (socket) =>
              new URL(socket.url()).searchParams.get("focus") === tid,
            timeout: 90_000,
          })
          .then((socket) =>
            socket.waitForEvent("framereceived", {
              predicate: ({ payload }) => {
                const message = JSON.parse(payload.toString());
                return (
                  message.type === "task_history_end" &&
                  String(message.tid) === tid
                );
              },
              timeout: 90_000,
            }),
          );
        const catalogComplete = page
          .goto(new URL(route, upstream).href, {
            waitUntil: "commit",
            timeout: 90_000,
          })
          .then(() =>
            page.waitForFunction(
              () =>
                performance.getEntriesByName("cydo:tasks-list:complete").length,
              null,
              { timeout: 90_000 },
            ),
          );
        await Promise.all([historyEnd, catalogComplete]);
      } finally {
        await context.close();
      }
    }
    for (let run = 1; run <= Number(iterations); run++) {
      captures.connections.length = 0;
      const { size: logStart } = await log.stat();
      const context = await browser.newContext({
        viewport: { width: 1440, height: 900 },
        serviceWorkers: "allow",
      });
      await context.addInitScript(observeDom, { sessionSelector });
      const page = await context.newPage();
      const cdp = await context.newCDPSession(page);
      const events = [];
      cdp.on("Tracing.dataCollected", ({ value }) => events.push(...value));
      await cdp.send("Tracing.start", {
        categories:
          "devtools.timeline,disabled-by-default-devtools.timeline,toplevel,blink.user_timing",
      });
      await page.goto(url, { waitUntil: "commit", timeout: 90_000 });
      await page.waitForFunction(
        () => performance.getEntriesByName("cydo:tasks-list:complete").length,
        null,
        { timeout: 90_000 },
      );
      await page.waitForFunction(
        () =>
          ["sidebar", "firstTaskRow", "session"].every(
            (key) => window.cydoBenchDom[key]?.afterFrameMs !== undefined,
          ),
        null,
        { timeout: 10_000 },
      );
      await page.evaluate(
        () =>
          new Promise((resolve) =>
            requestAnimationFrame(() => {
              requestAnimationFrame(() => {
                performance.mark("cydo-bench:settled");
                resolve();
              });
            }),
          ),
      );
      const { completeMarks, settledMarks, ...browserMetrics } =
        await page.evaluate(() => ({
          origin: performance.timeOrigin,
          path: location.pathname,
          dom: window.cydoBenchDom,
          sidebarRows: document.querySelectorAll(".sidebar-item[data-tid]")
            .length,
          measures: performance
            .getEntriesByType("measure")
            .filter(({ name }) => name.startsWith("cydo:tasks-list:"))
            .map(({ name, startTime, duration }) => ({
              name,
              startTime,
              duration,
            })),
          completeMarks: performance
            .getEntriesByName("cydo:tasks-list:complete", "mark")
            .map(({ startTime }) => startTime),
          settledMarks: performance
            .getEntriesByName("cydo-bench:settled", "mark")
            .map(({ startTime }) => startTime),
        }));
      const heap = await cdp.send("Runtime.getHeapUsage");
      const ended = once(cdp, "Tracing.tracingComplete");
      await cdp.send("Tracing.end");
      await ended;
      const signal = AbortSignal.timeout(90_000);
      while (
        !captures.connections.some(({ kind }) => kind === "notifications")
      ) {
        try {
          await once(captures.events, "progress", { signal });
        } catch (error) {
          throw new Error("Missing notification worker WebSocket capture", {
            cause: error,
          });
        }
      }
      const main = captures.connections.find(({ kind }) => kind === "main");
      assert(main, "Missing application WebSocket capture (build_id query)");
      const notifications = captures.connections.find(
        ({ kind }) => kind === "notifications",
      );
      const [mainWire, notificationWire] = await Promise.all(
        [main, notifications].map((capture) =>
          unpack(capture, run === 1, captures.events, signal),
        ),
      );
      const attentionTids = new Set(
        mainWire.messages
          .filter(({ message }) => message.type === "tasks_list")
          .flatMap(({ message }) =>
            message.tasks.filter(({ needsAttention }) => needsAttention),
          )
          .map(({ tid }) => tid),
      );
      const wireByConnection = Object.fromEntries(
        [
          [main, mainWire],
          [notifications, notificationWire],
        ].map(([capture, wire]) => [
          capture.kind,
          {
            offeredExtensions: capture.offeredExtensions,
            focus: capture.focus,
            ...summarizeWire(
              wire,
              browserMetrics.origin,
              run === 1,
              capture.kind,
              capture.focus,
              attentionTids,
            ),
          },
        ]),
      );
      assert.equal(
        captures.connections.length,
        2,
        "Unexpected WebSocket reconnect",
      );
      const { size: logEnd } = await log.stat();
      const logBytes = Buffer.alloc(logEnd - logStart);
      const { bytesRead } = await log.read(
        logBytes,
        0,
        logBytes.length,
        logStart,
      );
      const runLog = logBytes.toString("utf8", 0, bytesRead);
      const serverHistory = process.env.BENCH_HISTORY_LOG
        ? Array.from(
            runLog.matchAll(
              /Replayed history for task (\d+) \(start (\d+)\/(\d+), (\d+) context, (\d+) frames, (\d+) bytes, (\d+) ms selection(?:, (\d+) μs outline)?\)/g,
            ),
            ([
              ,
              tid,
              start,
              length,
              context,
              frames,
              bytes,
              selectionMs,
              outlineUs,
            ]) => ({
              tid: Number(tid),
              start: Number(start),
              length: Number(length),
              context: Number(context),
              frames: Number(frames),
              bytes: Number(bytes),
              selectionMs: Number(selectionMs),
              ...(outlineUs === undefined
                ? {}
                : { outlineUs: Number(outlineUs) }),
            }),
          )
        : undefined;
      const serverPackets = validateServerPackets(
        runLog,
        wireByConnection.main.buckets,
      );
      validateTaskListTimings(
        wireByConnection.main.buckets.length,
        completeMarks,
        browserMetrics.measures.map(({ name, startTime, duration }) => [
          name.slice("cydo:tasks-list:".length),
          startTime,
          duration,
        ]),
      );
      const [processedMs] = completeMarks;
      const [settledMs] = settledMarks;
      assert(
        settledMarks.length === 1 &&
          Number.isFinite(settledMs) &&
          settledMs >= processedMs,
        "missing or invalid settlement mark",
      );
      assert(
        Number.isFinite(browserMetrics.origin) &&
          browserMetrics.path &&
          Number.isSafeInteger(browserMetrics.sidebarRows) &&
          browserMetrics.sidebarRows > 0,
        "missing navigation or sidebar measurement",
      );
      for (const key of ["sidebar", "firstTaskRow", "session"]) {
        const point = browserMetrics.dom[key];
        assert(
          point &&
            Number.isFinite(point.domMs) &&
            Number.isFinite(point.afterFrameMs) &&
            point.domMs >= 0 &&
            point.afterFrameMs >= point.domMs,
          `missing or invalid ${key} DOM/paint proxy`,
        );
      }
      validateHeap(heap);
      let resume;
      if (reconnect) {
        const { size: resumeLogStart } = await log.stat();
        main.close();
        const ingestMs = await catalogIngest(page, "resume");
        const reconnected = captures.connections.filter(
          ({ kind }) => kind === "main",
        );
        assert.equal(
          reconnected.length,
          2,
          "expected exactly one application reconnect",
        );
        const [frame, extra] = await catalogWire(
          reconnected[1],
          captures.events,
        );
        assert.equal(frame?.message.type, "tasks_resume");
        assert.equal(extra, undefined);
        const resumeLog = Buffer.alloc(
          (await log.stat()).size - resumeLogStart,
        );
        await log.read(resumeLog, 0, resumeLog.length, resumeLogStart);
        const match =
          /task-list-resume base=(\d+) rev=(\d+) rows=(\d+) deleted=(\d+) build_us=(\d+) json_us=(\d+) bytes=(\d+)/.exec(
            resumeLog.toString(),
          );
        assert(match, "missing task-list-resume server log");
        const [, base, revision, rows, deleted, buildUs, jsonUs, bytes] =
          match.map(Number);
        assert.equal(base, frame.message.base_rev);
        assert.equal(revision, frame.message.catalog_rev);
        assert.equal(rows, frame.message.tasks.length);
        assert.equal(deleted, frame.message.deleted.length);
        assert.equal(bytes, frame.rawBytes);
        resume = {
          base,
          revision,
          rows,
          deleted,
          buildUs,
          jsonUs,
          bytes,
          wireBytes: frame.wireBytes,
          ingestMs,
        };
      }
      await context.close();
      const trace = summarizeTrace(events, processedMs);
      lines.push(
        JSON.stringify({
          serverPackets,
          serverHistory,
          ...(resume && { resume }),
          run,
          browser: browser.version(),
          ...browserMetrics,
          processedMs,
          settledMs,
          heap,
          wireByConnection,
          trace,
        }),
      );
    }
    process.stdout.write(lines.join("\n") + "\n");
  } finally {
    await log.close();
    await browser.close();
    proxy.close();
  }
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(resolve(process.argv[1])).href
)
  await main();
