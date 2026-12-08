import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import {
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  rename,
  rm,
  writeFile,
} from "node:fs/promises";
import { basename, dirname, join, resolve } from "node:path";
import sourceMaps from "../../web/node_modules/source-map-js/source-map.js";
import { validateHeap, validateTaskListTimings } from "./task-list.mjs";

export function validateCpuProfile(profile) {
  const { startTime, endTime, nodes, samples, timeDeltas } = profile;
  assert(
    Number.isSafeInteger(startTime) &&
      Number.isSafeInteger(endTime) &&
      endTime >= startTime,
    "invalid CPU profile startTime or endTime",
  );
  assert(Array.isArray(nodes) && nodes.length, "missing CPU profile nodes");
  const byId = new Map();
  for (const { id, callFrame, children } of nodes) {
    assert(
      Number.isSafeInteger(id) && !byId.has(id),
      `invalid or duplicate CPU profile node id ${id}`,
    );
    assert(
      callFrame &&
        typeof callFrame.functionName === "string" &&
        typeof callFrame.url === "string" &&
        Number.isSafeInteger(callFrame.lineNumber) &&
        Number.isSafeInteger(callFrame.columnNumber),
      `invalid CPU profile callFrame for node ${id}`,
    );
    assert(
      children === undefined || Array.isArray(children),
      `invalid CPU profile children for node ${id}`,
    );
    byId.set(id, children ?? []);
  }

  const children = new Set();
  for (const branch of byId.values()) {
    for (const id of branch) {
      assert(
        byId.has(id) && !children.has(id),
        `unknown or duplicate CPU profile child id ${id}`,
      );
      children.add(id);
    }
  }
  const roots = [...byId.keys()].filter((id) => !children.has(id));
  assert.equal(roots.length, 1, "expected exactly one CPU profile root");
  const pending = roots;
  let visited = 0;
  while (pending.length) {
    const id = pending.pop();
    visited++;
    for (const child of byId.get(id)) pending.push(child);
  }
  assert.equal(
    visited,
    nodes.length,
    "CPU profile nodes must all be reachable from the root",
  );

  assert(
    Array.isArray(samples) && samples.length,
    "missing CPU profile samples",
  );
  assert(
    Array.isArray(timeDeltas) && samples.length === timeDeltas.length,
    "CPU profile samples and timeDeltas must have equal length",
  );
  let timestamp = startTime;
  for (const [index, node] of samples.entries()) {
    assert(byId.has(node), `unknown CPU profile sample node ${node}`);
    const delta = timeDeltas[index];
    assert(
      Number.isSafeInteger(delta),
      `invalid CPU profile timeDelta at index ${index}`,
    );
    timestamp += delta;
    assert(
      Number.isSafeInteger(timestamp) &&
        timestamp >= startTime &&
        timestamp <= endTime,
      `CPU profile sample timestamp out of bounds at index ${index}`,
    );
  }
}

export function sampleWeights(profile) {
  let timestamp = 0;
  const points = profile.samples.map((node, index) => {
    timestamp += profile.timeDeltas[index];
    return { node, timestamp };
  });
  points.sort((a, b) => a.timestamp - b.timestamp);
  let lo = 0;
  return points.map(({ node, timestamp: hi }) => {
    const interval = { node, lo, hi };
    lo = hi;
    return interval;
  });
}

export async function symbolize(profile, origin) {
  const maps = new Map();
  const symbols = {};
  for (const { id, callFrame } of profile.nodes) {
    const { url, lineNumber, columnNumber } = callFrame;
    if (!url.startsWith(origin + "/") || lineNumber < 0) continue;
    const asset = new URL(url).pathname;
    if (!maps.has(asset)) {
      const file = await readFile(join("web/dist", asset + ".map"), "utf8");
      maps.set(asset, new sourceMaps.SourceMapConsumer(JSON.parse(file)));
    }
    const original = maps.get(asset).originalPositionFor({
      line: lineNumber + 1,
      column: columnNumber,
    });
    if (original.source)
      symbols[id] = { source: original.source, line: original.line };
  }
  return symbols;
}

export function validateCatalogTrial(trial, packetCount, route) {
  assert(Array.isArray(trial.marks), "invalid catalog completion marks");
  validateTaskListTimings(
    packetCount,
    trial.marks.map((mark) => {
      assert(
        Array.isArray(mark) && mark.length === 2,
        "invalid catalog completion mark",
      );
      const [name, start] = mark;
      assert.equal(
        name,
        "cydo:tasks-list:complete",
        "invalid catalog completion mark",
      );
      return start;
    }),
    trial.spans,
  );
  const { sidebarRows, welcomeMounted } = trial;
  assert(
    Number.isSafeInteger(sidebarRows) &&
      sidebarRows >= 0 &&
      typeof welcomeMounted === "boolean" &&
      (route === "/" ? welcomeMounted : sidebarRows > 0),
    "missing catalog view measurement",
  );
}

export function validateCatalogRun(run, profile) {
  const { browser, route, search, network, runs, packets, trials } = run;
  assert(
    typeof browser === "string" && browser.length,
    "missing catalog browser",
  );
  assert(
    typeof route === "string" &&
      route.startsWith("/") &&
      !route.startsWith("//"),
    "invalid catalog route",
  );
  assert(typeof search === "boolean", "invalid catalog search setting");
  assert(
    network &&
      Number.isFinite(network.rate) &&
      network.rate >= 0 &&
      Number.isFinite(network.latency) &&
      Number.isFinite(network.latency * 2) &&
      network.latency >= 0,
    "invalid catalog network settings",
  );
  assert(Number.isSafeInteger(runs) && runs >= 0, "invalid catalog runs");
  assert(
    Array.isArray(trials) && trials.length === runs,
    "catalog trial count must match runs",
  );
  const { counts, bytes } = packets;
  assert(
    Array.isArray(counts) &&
      Array.isArray(bytes) &&
      counts.length &&
      counts.length === bytes.length &&
      counts.every((count) => Number.isSafeInteger(count) && count >= 0) &&
      bytes.every((size) => Number.isSafeInteger(size) && size > 0),
    "invalid catalog packet counts or bytes",
  );
  for (const trial of trials) validateCatalogTrial(trial, counts.length, route);

  validateCatalogTrial(run.profile, counts.length, route);
  const { navigationStart, retainedHeap, symbols } = run.profile;
  assert(
    Number.isFinite(navigationStart) &&
      navigationStart > 0 &&
      Number.isFinite(navigationStart * 1000),
    "missing profile navigation start",
  );
  validateHeap(retainedHeap);
  validateCpuProfile(profile);
  const nodeKeys = new Set(profile.nodes.map(({ id }) => String(id)));
  assert(
    symbols && typeof symbols === "object" && !Array.isArray(symbols),
    "missing profile symbol map",
  );
  for (const [id, symbol] of Object.entries(symbols)) {
    assert(
      nodeKeys.has(id) &&
        typeof symbol?.source === "string" &&
        Number.isSafeInteger(symbol.line),
      `invalid CPU profile symbol for node ${id}`,
    );
  }
}

function profileDigest(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

export async function writeCatalogRun(output, run, profile) {
  validateCatalogRun(run, profile);
  const profileBytes = Buffer.from(JSON.stringify(profile));
  const manifest = { ...run, profileSha256: profileDigest(profileBytes) };
  const destination = resolve(output);
  assert(!existsSync(destination), "output must be a new path");
  const parent = dirname(destination);
  await mkdir(parent, { recursive: true });
  const staging = await mkdtemp(
    join(parent, "." + basename(destination) + "."),
  );
  try {
    await writeFile(join(staging, "run.json"), JSON.stringify(manifest));
    await writeFile(join(staging, "profile.cpuprofile"), profileBytes);
    await rename(staging, destination);
  } catch (error) {
    await rm(staging, { recursive: true, force: true });
    throw error;
  }
}

export async function readCatalogRun(dir) {
  const entries = (await readdir(dir)).sort();
  assert.deepEqual(
    entries,
    ["profile.cpuprofile", "run.json"],
    "expected exactly run.json and profile.cpuprofile",
  );
  const [manifest, profileBytes] = await Promise.all([
    readFile(join(dir, "run.json"), "utf8"),
    readFile(join(dir, "profile.cpuprofile")),
  ]);
  const run = JSON.parse(manifest);
  assert.equal(
    run.profileSha256,
    profileDigest(profileBytes),
    "CPU profile SHA-256 does not match run.json",
  );
  const profile = JSON.parse(profileBytes.toString("utf8"));
  validateCatalogRun(run, profile);
  return { run, profile };
}
