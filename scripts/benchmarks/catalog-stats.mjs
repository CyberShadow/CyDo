import { basename } from "node:path";
import { readCatalogRun, sampleWeights } from "./catalog-run.mjs";

const { run, profile } = await readCatalogRun(process.argv[2]);
const phases = ["decode", "parse", "ingest"];
const { runs, browser, network } = run;
const lines = [
  `Catalog runs=${runs} browser=${browser} network=${network.rate ? network.rate / 125 + " mbit/s" : "unlimited"}, ${network.latency * 2} ms RTT`,
];

if (runs > 0) {
  lines.push(`Median of ${runs} runs (ms)`);
  for (const phase of phases) {
    const totals = run.trials
      .map(({ spans }) =>
        spans
          .filter(([name]) => name === phase)
          .reduce((sum, [, , duration]) => sum + duration, 0),
      )
      .sort((a, b) => a - b);
    const lower = totals[Math.floor((runs - 1) / 2)];
    const upper = totals[Math.floor(runs / 2)];
    const median = lower + (upper - lower) / 2;
    lines.push(`${phase.padEnd(7)} ${median.toFixed(1).padStart(9)}`);
  }
}

const { spans, navigationStart, symbols } = run.profile;
const windows = Object.fromEntries(
  phases.map((phase) => [
    phase,
    spans
      .filter(([name]) => name === phase)
      .map(([, start, duration]) => [start, start + duration]),
  ]),
);
windows.other = [[windows.decode[0][0], Infinity]];

const names = new Map();
const parents = new Map();
for (const { id, callFrame, children } of profile.nodes) {
  const { functionName, lineNumber, columnNumber } = callFrame;
  const name =
    functionName || `anonymous:${lineNumber + 1}:${columnNumber + 1}`;
  const symbol = symbols[id];
  names.set(id, {
    frame: symbol
      ? `${name} [${basename(symbol.source)}:${symbol.line}]`
      : name,
    module: symbol ? basename(symbol.source) : "",
  });
  for (const child of children ?? []) parents.set(child, id);
}

const stacks = new Map();
function stack(node) {
  if (!stacks.has(node)) {
    const frames = [];
    for (let id = node; id !== undefined; id = parents.get(id))
      frames.push(names.get(id));
    stacks.set(node, frames);
  }
  return stacks.get(node);
}

function add(totals, key, elapsed) {
  totals.set(key, (totals.get(key) ?? 0) + elapsed);
}

const navigation = navigationStart * 1000;
const intervals = sampleWeights(profile).map(({ node, lo, hi }) => ({
  node,
  lo: (profile.startTime + lo) / 1000 - navigation,
  hi: (profile.startTime + hi) / 1000 - navigation,
}));
const matchedWindows = phases.flatMap((phase) => windows[phase]);

lines.push("", "profile, milliseconds, Chrome sample weights by timing window");
for (const phase of [...phases, "other"]) {
  const self = new Map();
  const inclusive = new Map();
  const moduleSelf = new Map();
  const moduleTotal = new Map();
  for (const { node, lo, hi } of intervals) {
    const overlap = (ranges) =>
      ranges.reduce(
        (weight, [start, end]) =>
          weight + Math.max(0, Math.min(hi, end) - Math.max(lo, start)),
        0,
      );
    const weight =
      overlap(windows[phase]) -
      (phase === "other" ? overlap(matchedWindows) : 0);
    if (weight <= 0) continue;
    const frames = stack(node);
    add(self, frames[0].frame, weight);
    for (const frame of new Set(frames.map(({ frame }) => frame)))
      add(inclusive, frame, weight);
    add(moduleSelf, frames[0].module, weight);
    for (const module of new Set(frames.map(({ module }) => module)))
      add(moduleTotal, module, weight);
  }
  const elapsed = [...self.values()].reduce((sum, value) => sum + value, 0);
  lines.push("", `${phase} (${elapsed.toFixed(1)} ms)`);
  const top = [...inclusive].sort((a, b) => b[1] - a[1]).slice(0, 35);
  for (const [frame, total] of top) {
    lines.push(
      `${(self.get(frame) ?? 0).toFixed(1).padStart(7)} ${total.toFixed(1).padStart(7)} ${frame}`,
    );
  }
  for (const module of [
    "preact.module.js",
    "hooks.module.js",
    "Sidebar.tsx",
    "sidebarLayout.ts",
    "WelcomePage.tsx",
    "SearchPopup.tsx",
  ]) {
    lines.push(
      `${(moduleSelf.get(module) ?? 0).toFixed(1).padStart(7)} ${(moduleTotal.get(module) ?? 0).toFixed(1).padStart(7)} ${module} (module)`,
    );
  }
}

process.stdout.write(lines.join("\n") + "\n");
