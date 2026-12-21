// Vitest's worker start waits are hardcoded. They are hang detectors, so
// they share the hang budget.
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { hangTimeout } from "../src/test-support/hangTimeout.ts";

const directory = "node_modules/vitest/dist/chunks";
const chunks = readdirSync(directory)
  .filter((name) => name.endsWith(".js"))
  .map((name) => {
    const path = join(directory, name);
    const source = readFileSync(path, "utf8");
    return { path, source, rewritten: source };
  });

for (const [name, original] of [
  ["START_TIMEOUT", "6e4"],
  ["WORKER_START_TIMEOUT", "9e4"],
]) {
  const declaration = `const ${name} = ${original};`;
  const pattern = new RegExp(`^${declaration}$`, "gm");
  const occurrences = chunks.reduce(
    (count, { source }) => count + [...source.matchAll(pattern)].length,
    0,
  );
  if (occurrences !== 1) {
    throw new Error(
      `Expected exactly one Vitest declaration "${declaration}", found ${occurrences}`,
    );
  }
  for (const chunk of chunks) {
    chunk.rewritten = chunk.rewritten.replace(
      pattern,
      `const ${name} = ${hangTimeout};`,
    );
  }
}

for (const { path, source, rewritten } of chunks) {
  if (source !== rewritten) writeFileSync(path, rewritten);
}
