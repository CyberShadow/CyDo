import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import {
  resolveCli,
  resolveInput,
  resolveReader,
  resolveSdk,
} from "./artifacts.mjs";
import { parseImage, readImage, bunRevisions } from "./image.mjs";

export function dumpStrings(reader, path) {
  const { status, signal, stdout, stderr, error } = spawnSync(
    reader.path,
    ["build", "--aot-stored-strings", path],
    { maxBuffer: 128 * 1024 * 1024 },
  );
  if (error) throw error;
  const diagnostics = stderr.toString("utf8");
  if (status !== 0) {
    throw new Error(
      `Bun string reader failed (${signal ?? `exit ${status}`}): ${diagnostics.trimEnd()}`,
    );
  }
  const strings = stdout.toString("utf8").split("\0");
  if (strings.at(-1) === "") strings.pop();
  return { strings, status, stderr: diagnostics, bytes: stdout.length };
}

export async function fetchCommand(versions) {
  for (const version of versions) {
    const cli = await resolveCli(version);
    const sdk = await resolveSdk(version, cli);
    const image = readImage(cli.path);
    const reader = await resolveReader(image.version, {
      ...cli,
      stamp: image.stamp,
    });
    console.log(
      JSON.stringify(
        {
          ...cli.identity,
          sdkVersion: sdk.version,
          sdkIntegrity: sdk.integrity,
          cli: cli.path,
          sdk: sdk.path,
          reader: reader.path,
        },
        null,
        2,
      ),
    );
  }
}

export async function infoCommand([input]) {
  const cli = await resolveInput(input);
  const data = readFileSync(cli.path);
  const image = parseImage(data);
  const reader = await resolveReader(image.version, {
    ...cli,
    stamp: image.stamp,
  });
  const dump = dumpStrings(reader, cli.path);
  console.log(`${cli.label}: ${cli.path}
Bun revision: ${bunRevisions(data, image.graph).join(", ") || "banner unavailable"}
Graph flags: 0x${image.graph.flags.toString(16)}
Modules: ${image.graph.modules}
AOT format ${image.version}, stamp 0x${image.stamp.toString(16)}
Section sizes (bytes): ${image.sections.map((section, index) => `${index}=${section.length}`).join(", ")}
Layouts: ${image.layouts.size}
Functions: ${image.functionStarts.length - 1}
String headers: ${image.strings.length}
String constants: ${image.constantCount} (${image.placedCount} placed)
Reader: ${reader.revision}`);
  if (dump.stderr) process.stdout.write(dump.stderr);
}

export async function stringsCommand([input], { grep }) {
  const pattern = grep === undefined ? undefined : new RegExp(grep);
  const cli = await resolveInput(input);
  const image = readImage(cli.path);
  const reader = await resolveReader(image.version, {
    ...cli,
    stamp: image.stamp,
  });
  const dump = dumpStrings(reader, cli.path);
  console.error(`${cli.label}: ${cli.path}
AOT format ${image.version} reader: ${reader.revision}
Raw dump: ${dump.bytes} bytes`);
  if (dump.stderr) process.stderr.write(dump.stderr);
  const matches = pattern
    ? dump.strings.filter((string) => pattern.test(string))
    : dump.strings;
  if (matches.length) {
    process.stdout.write(
      matches.map((string) => JSON.stringify(string)).join("\n") + "\n",
    );
  }
}
