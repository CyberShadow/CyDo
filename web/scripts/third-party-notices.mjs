import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// khroma publishes its MIT license text without a package.json license field.
const licenseOverrides = new Map([["khroma@2.1.0", "MIT"]]);
const usedLicenseOverrides = new Set();

const [, , output] = process.argv;
const [, ...dependencies] = execFileSync(
  "npm",
  ["ls", "--omit=dev", "--all", "--parseable"],
  { encoding: "utf8" }
)
  .trimEnd()
  .split("\n");

const notices = [...new Set(dependencies)].sort().map((directory) => {
  const { name, version, license } = JSON.parse(
    readFileSync(join(directory, "package.json"), "utf8")
  );
  const files = readdirSync(directory)
    .filter((filename) => /^(LICENSE|COPYING|NOTICE)/i.test(filename))
    .sort();
  const packageId = `${name}@${version}`;
  const override = licenseOverrides.get(packageId);
  if (override) {
    if (license !== undefined) {
      throw new Error(`Remove the license override for ${packageId}`);
    }
    if (usedLicenseOverrides.has(packageId)) {
      throw new Error(`License override used more than once for ${packageId}`);
    }
    usedLicenseOverrides.add(packageId);
  }
  const licenseId = override ?? license;
  if (typeof licenseId !== "string" || !licenseId.trim()) {
    throw new Error(`Missing license metadata for ${packageId}`);
  }
  if (files.length === 0) {
    throw new Error(`Missing license text for ${name}@${version}`);
  }

  const texts = files.map((filename) => {
    const licenseText = readFileSync(
      join(directory, filename),
      "utf8"
    ).trimEnd();
    if (licenseText.length === 0) {
      throw new Error(`Blank license text in ${filename} for ${packageId}`);
    }
    return licenseText;
  });
  return [`${packageId} (${licenseId.trim()})`, ...texts].join("\n\n");
});

for (const packageId of licenseOverrides.keys()) {
  if (!usedLicenseOverrides.has(packageId)) {
    throw new Error(`Unused license override for ${packageId}`);
  }
}

const vendor = fileURLToPath(new URL("../src/vendor/", import.meta.url));
for (const directory of readdirSync(vendor).sort()) {
  const path = join(vendor, directory);
  if (!readdirSync(path).includes("LICENSE")) continue;
  const license = readFileSync(join(path, "LICENSE"), "utf8").trimEnd();
  notices.push(`vendored: ${directory}\n\n${license}`);
}

writeFileSync(output, notices.join("\n\n") + "\n");
