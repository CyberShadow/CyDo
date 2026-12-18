import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";

const target = "x86_64-pc-windows-msvc";
const describe = spawnSync(
  "dub",
  ["describe", "--compiler=ldc2", "--skip-registry=all", `--arch=${target}`],
  { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] },
);
if (describe.error) throw describe.error;
if (describe.status !== 0) process.exit(1);

const { targets } = JSON.parse(describe.stdout);
const { buildSettings: settings } = targets.find(({ rootPackage }) => rootPackage === "cydo");
const modules = new Map();
for (const { rootPackage, buildSettings } of targets) {
  if (rootPackage !== "cydo" && !rootPackage.startsWith("cydo:")) continue;
  for (const file of buildSettings.sourceFiles) {
    const path = relative("source", file);
    if (!path.startsWith("cydo/")) continue;
    const name = path.replace(/(?:\/package)?\.d$/, "").replaceAll("/", ".");
    modules.set(name, file);
  }
}

const allowlist = readFileSync("scripts/windows/semantic-allowlist.txt", "utf8");
const sources = allowlist
  .split("\n")
  .map((line) => line.split("#", 1)[0].trim())
  .filter(Boolean)
  .map((name) => {
    const file = modules.get(name);
    if (!file) {
      console.error(`Windows semantic allowlist module not found in the DUB application graph: ${name}`);
      process.exit(1);
    }
    return { name, file };
  });

// The application target includes the import paths and versions of both
// backend subpackages. Its D flags include the Windows target triple.
const flags = [
  "-o-",
  ...settings.dflags,
  ...settings.importPaths.map((path) => `-I=${path}`),
  ...settings.stringImportPaths.map((path) => `-J=${path}`),
  ...settings.versions.map((version) => `-d-version=${version}`),
  ...settings.debugVersions.map((version) => `-d-debug=${version}`),
  ...(settings.options.includes("debugMode") ? ["-d-debug"] : []),
  ...(settings.options.includes("debugInfo") ? ["-g"] : []),
  ...(settings.options.includes("warningsAsErrors") ? ["-w"] : []),
  ...(settings.options.includes("lowmem") ? ["-lowmem"] : []),
];

const tempDir = mkdtempSync(join(tmpdir(), "cydo-windows-semantics-"));
try {
  const description = join(tempDir, "modules.json");
  const compile = spawnSync(
    "ldc2",
    [...flags, "-X", `-Xf=${description}`, ...sources.map(({ file }) => file)],
    { stdio: "inherit" },
  );
  if (compile.error) throw compile.error;
  process.exitCode = compile.status ?? 1;
  if (compile.status === 0) {
    const declaredModules = new Map(
      JSON.parse(readFileSync(description, "utf8")).map(({ file, name }) => [file, name]),
    );
    for (const { name, file } of sources) {
      const declared = declaredModules.get(file);
      if (declared !== name) {
        console.error(
          `Windows semantic allowlist expected ${name}, but LDC reported ${declared ?? "no module"} for ${relative(".", file)}`,
        );
        process.exitCode = 1;
      }
    }
  }
} finally {
  rmSync(tempDir, { recursive: true });
}
