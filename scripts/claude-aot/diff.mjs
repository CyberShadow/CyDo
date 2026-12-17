import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { resolveInput, resolveReader, resolveSdk } from "./lib/artifacts.mjs";
import { bunRevisions, parseImage } from "./lib/image.mjs";
import { changes, code, setDiff, table } from "./lib/report.mjs";
import {
  declarationInventory,
  identifierLike,
  wrapperLiterals,
} from "./lib/sdk.mjs";
import { dumpStrings } from "./lib/strings.mjs";

async function snapshot(input, noSdk) {
  const cli = await resolveInput(input);
  if (!cli.identity && !noSdk) throw new Error("local files require --no-sdk");
  const sdk = noSdk ? undefined : await resolveSdk(input, cli);
  const data = readFileSync(cli.path);
  const image = parseImage(data);
  const reader = await resolveReader(image.version, {
    ...cli,
    stamp: image.stamp,
  });
  const dump = dumpStrings(reader, cli.path);
  const layouts = new Map();
  for (const fields of image.layouts.values()) {
    const names = [...new Set(fields.map(({ name }) => name))].sort();
    layouts.set(JSON.stringify(names), names);
  }

  const inventory =
    sdk &&
    declarationInventory(readFileSync(join(sdk.path, "sdk.d.ts"), "utf8"));
  return {
    header: {
      "CLI version": cli.identity?.version ?? `${cli.label} (${cli.path})`,
      "SHA-256":
        cli.identity?.sha256 ?? createHash("sha256").update(data).digest("hex"),
      "Installer commit": cli.identity?.commit ?? "unavailable",
      "Bun revision":
        bunRevisions(data, image.graph).join(", ") || "banner unavailable",
      "AOT format": image.version,
      Stamp: `0x${image.stamp.toString(16).padStart(16, "0")}`,
      Reader: reader.revision,
      Layouts: image.layouts.size,
      Functions: image.functionStarts.length - 1,
      "String headers": image.strings.length,
      "String constants": image.constantCount,
      "Stored strings": dump.strings.length,
      "Uncovered bytes": dump.stderr.trim(),
      SDK: sdk?.version ?? "skipped (--no-sdk)",
    },
    strings: new Set(dump.strings),
    layouts,
    fields: new Set([...layouts.values()].flat()),
    sdk: sdk && {
      inventory,
      discriminants: new Set(
        Object.keys(inventory.stdout).flatMap((name) => name.split("/")),
      ),
      literals: wrapperLiterals(sdk.path),
    },
  };
}

function layoutChanges(before, after, focus) {
  const filter = (layouts) =>
    new Set(
      [...layouts]
        .filter(([, names]) => !focus || names.some((name) => focus.has(name)))
        .map(([key]) => key),
    );
  const { added, removed } = setDiff(filter(before), filter(after));
  // A pair with positive Jaccard similarity shares at least one field.
  const byField = new Map();
  for (const key of removed) {
    for (const name of before.get(key)) {
      if (!byField.has(name)) byField.set(name, []);
      byField.get(name).push(key);
    }
  }

  const matched = new Set();
  const pairs = [];
  const newLayouts = [];
  for (const key of added) {
    const names = after.get(key);
    const overlaps = new Map();
    for (const name of names) {
      for (const candidate of byField.get(name) ?? []) {
        overlaps.set(candidate, (overlaps.get(candidate) ?? 0) + 1);
      }
    }
    let bestKey;
    let bestScore = 0.5;
    for (const [candidate, count] of overlaps) {
      const score =
        count / (names.length + before.get(candidate).length - count);
      if (
        score > bestScore ||
        (score === bestScore && (bestKey === undefined || candidate < bestKey))
      ) {
        bestKey = candidate;
        bestScore = score;
      }
    }
    if (bestKey === undefined) {
      newLayouts.push(key);
      continue;
    }

    matched.add(bestKey);
    const base = before.get(bestKey);
    const fields = setDiff(new Set(base), new Set(names));
    pairs.push([
      code(base),
      code(names),
      `+${code(fields.added)} −${code(fields.removed)} (base ${base.length} fields)`,
    ]);
  }
  return [
    `Paired layouts (${pairs.length})`,
    ...(pairs.length
      ? [table(["Old fields", "New fields", "Change"], pairs)]
      : []),
    changes(
      {
        added: newLayouts,
        removed: removed.filter((key) => !matched.has(key)),
      },
      (key) => code(JSON.parse(key)),
    ),
  ].join("\n\n");
}

function inventoryChanges(before, after) {
  const oldNames = new Set(Object.keys(before));
  const newNames = new Set(Object.keys(after));
  const rows = [...oldNames.union(newNames)].sort().flatMap((name) => {
    const { added, removed } = setDiff(
      new Set(oldNames.has(name) ? before[name] : []),
      new Set(newNames.has(name) ? after[name] : []),
    );
    return added.length ||
      removed.length ||
      !oldNames.has(name) ||
      !newNames.has(name)
      ? [[code(name), code(added), code(removed)]]
      : [];
  });
  return [
    changes(setDiff(oldNames, newNames)),
    ...(rows.length
      ? [table(["Name", "Added keys", "Removed keys"], rows)]
      : []),
  ].join("\n\n");
}

function markLiteral(literal, { fields, sdk }) {
  const marks = [];
  if (fields.has(literal)) marks.push("layout field");
  if (sdk.discriminants.has(literal)) marks.push("stdout discriminant");
  if (/^[a-z][a-z0-9]*(?:-[a-z0-9]+)+$/.test(literal))
    marks.push("journal-like name");
  return [code(literal), ...marks].join(" · ");
}

export async function diffCommand([oldInput, newInput], options) {
  const noSdk = options["no-sdk"];
  const before = await snapshot(oldInput, noSdk);
  const after =
    oldInput === newInput ? before : await snapshot(newInput, noSdk);
  const highlight = new Set(["Bun revision", "AOT format", "Stamp"]);
  const report = [
    "# Claude Code static diff",
    table(
      ["Artifact", "Old", "New"],
      Object.entries(before.header).map(([field, oldValue]) => {
        const newValue = after.header[field];
        return highlight.has(field) && oldValue !== newValue
          ? [`**${field}**`, `**${oldValue}**`, `**${newValue}**`]
          : [field, oldValue, newValue];
      }),
    ),
  ];
  const strings = setDiff(before.strings, after.strings);
  const prose = (value) => value.length >= 24 && /\s/.test(value);
  const stringSections = [
    ["Identifier-like strings", (value) => identifierLike.test(value)],
    ["Prose strings", prose],
  ];
  if (options["all-strings"]) {
    stringSections.push([
      "Other strings",
      (value) => !identifierLike.test(value) && !prose(value),
    ]);
  }
  for (const [title, matches] of stringSections) {
    report.push(
      `## ${title}`,
      changes({
        added: strings.added.filter(matches),
        removed: strings.removed.filter(matches),
      }),
    );
  }
  report.push(
    "## Layout field names",
    changes(setDiff(before.fields, after.fields)),
    "## Layouts",
    layoutChanges(
      before.layouts,
      after.layouts,
      options.focus === undefined
        ? undefined
        : new Set(options.focus.split(",")),
    ),
  );
  if (!noSdk) {
    const oldSdk = before.sdk.inventory;
    const newSdk = after.sdk.inventory;
    report.push(
      "## SDK declarations",
      "### Stdout discriminants",
      inventoryChanges(oldSdk.stdout, newSdk.stdout),
      "### Control request subtypes",
      inventoryChanges(oldSdk.controls, newSdk.controls),
      "### Initialize response keys",
      changes(
        setDiff(
          new Set(oldSdk.initializeResponse),
          new Set(newSdk.initializeResponse),
        ),
      ),
      "### Exported declarations",
      inventoryChanges(oldSdk.exported, newSdk.exported),
      "## SDK wrapper literals",
      changes(
        setDiff(before.sdk.literals, after.sdk.literals),
        (literal, direction) =>
          markLiteral(literal, direction === "added" ? after : before),
      ),
    );
  }
  const markdown = report.join("\n\n") + "\n";
  if (options.out === undefined) process.stdout.write(markdown);
  else writeFileSync(options.out, markdown);
}
