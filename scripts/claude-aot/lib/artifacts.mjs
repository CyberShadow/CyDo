import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { chmod, mkdir, rename, writeFile } from "node:fs/promises";
import { basename, join, resolve } from "node:path";
import {
  archiveMembers,
  cacheRoot,
  downloadArchive,
  extractMember,
  fetchJson,
  hash,
  match,
  packument,
  publish,
  readJson,
  scratch,
} from "./cache.mjs";

const cliPackage = "@anthropic-ai/claude-code-linux-x64";
const sdkPackage = "@anthropic-ai/claude-agent-sdk";
const installedHash = (manifest) => manifest.platforms["linux-x64"].checksum;

function writeJson(path, data) {
  return writeFile(path, JSON.stringify(data, null, 2) + "\n");
}

function requireVersion(version) {
  if (!/^\d+\.\d+\.\d+$/.test(version))
    throw new Error(`expected a CLI version: ${version}`);
}

async function verifyCli(dir, version) {
  const path = join(dir, "claude");
  const provenancePath = join(dir, "provenance.json");
  const provenance = readJson(provenancePath);
  const manifest = readJson(join(dir, "installer-manifest.json"));
  const npm = readJson(join(dir, "npm-release.json"));
  match("installer manifest version", version, manifest.version);
  match("CLI npm version", version, npm.version);
  const identity = {
    version: manifest.version,
    sha256: installedHash(manifest),
    commit: manifest.commit,
    buildDate: manifest.buildDate,
    cliIntegrity: npm.integrity,
    verifiedAt: npm.verifiedAt,
  };
  for (const [field, expected] of Object.entries(identity)) {
    if (typeof expected !== "string" || !expected) {
      throw new Error(
        `CLI identity ${field}: expected a nonempty string, actual ${expected}`,
      );
    }
    match(`CLI provenance ${field}`, expected, provenance[field]);
  }
  match("CLI binary SHA-256", identity.sha256, await hash(path));
  return { path, manifest, identity, provenancePath, label: version };
}

export async function resolveCli(version) {
  requireVersion(version);
  const dir = join(cacheRoot, "claude", version);

  if (!existsSync(dir)) {
    await scratch(async (temp) => {
      const [manifest, metadata] = await Promise.all([
        fetchJson(
          `https://downloads.claude.ai/claude-code-releases/${version}/manifest.json`,
        ),
        packument(cliPackage),
      ]);
      const release = metadata.versions[version];
      if (!release) throw new Error(`${cliPackage} has no version ${version}`);
      match("CLI npm version", version, release.version);
      const { tarball, integrity } = release.dist;
      const archive = await downloadArchive(tarball, temp, integrity);
      const staged = join(temp, "cli");
      await mkdir(staged);
      const binary = join(staged, "claude");
      extractMember(archive, "package/claude", binary);
      await chmod(binary, 0o555);
      const verifiedAt = new Date().toISOString();
      await Promise.all([
        writeJson(join(staged, "installer-manifest.json"), manifest),
        writeJson(join(staged, "npm-release.json"), {
          version: release.version,
          integrity,
          verifiedAt,
        }),
        writeJson(join(staged, "provenance.json"), {
          version,
          sha256: installedHash(manifest),
          commit: manifest.commit,
          buildDate: manifest.buildDate,
          cliIntegrity: integrity,
          verifiedAt,
        }),
      ]);
      await verifyCli(staged, version);
      await publish(staged, dir);
    });
  }

  return verifyCli(dir, version);
}

export function resolveInput(input) {
  return input.includes("/")
    ? { path: resolve(input), label: "unverified local file" }
    : resolveCli(input);
}

async function verifySdk(dir, manifest) {
  const path = join(dir, "package");
  const record = readJson(join(dir, "provenance.json"));
  const pkgPath = join(path, "package.json");
  const manifestPath = join(path, "manifest.json");
  const [packageSha256, manifestSha256] = await Promise.all([
    hash(pkgPath),
    hash(manifestPath),
  ]);
  match("SDK package.json SHA-256", record.packageSha256, packageSha256);
  match("SDK manifest.json SHA-256", record.manifestSha256, manifestSha256);

  const pkg = readJson(pkgPath);
  match("SDK package version", record.version, pkg.version);
  match(
    "SDK package claudeCodeVersion",
    manifest.version,
    pkg.claudeCodeVersion,
  );
  const sdkManifest = readJson(manifestPath);
  match("SDK bundled manifest version", manifest.version, sdkManifest.version);
  match("SDK bundled manifest commit", manifest.commit, sdkManifest.commit);
  match(
    "SDK bundled manifest linux-x64 SHA-256",
    installedHash(manifest),
    installedHash(sdkManifest),
  );
  return { path, version: pkg.version, integrity: record.integrity };
}

export async function resolveSdk(version, cli) {
  cli ??= await resolveCli(version);
  const dir = join(cacheRoot, "sdk", cli.identity.version);

  if (!existsSync(dir)) {
    await scratch(async (temp) => {
      const metadata = await packument(sdkPackage);
      const matches = Object.values(metadata.versions).filter(
        (entry) => entry.claudeCodeVersion === version,
      );
      if (!matches.length)
        throw new Error(`no SDK declares claudeCodeVersion ${version}`);
      if (matches.length !== 1) {
        throw new Error(
          `claudeCodeVersion ${version}: expected one SDK, actual ${matches.map((entry) => entry.version).join(", ")}`,
        );
      }
      const release = matches[0];
      requireVersion(release.version);
      const { tarball, integrity } = release.dist;
      const archive = await downloadArchive(tarball, temp, integrity);
      const staged = join(temp, "sdk");
      const packageDir = join(staged, "package");
      await mkdir(packageDir, { recursive: true });
      for (const member of archiveMembers(archive)) {
        const supported = /^package\/[\w.-]+\.(?:json|ts|mjs|cjs|js)$/.test(
          member,
        );
        if (!supported && /\.(?:mjs|cjs|js)$/.test(member)) {
          throw new Error(
            `SDK archive has an unsupported JavaScript member path: ${member}`,
          );
        }
        if (supported) {
          extractMember(archive, member, join(packageDir, basename(member)));
        }
      }
      const [packageSha256, manifestSha256] = await Promise.all([
        hash(join(packageDir, "package.json")),
        hash(join(packageDir, "manifest.json")),
      ]);
      await writeJson(join(staged, "provenance.json"), {
        version: release.version,
        integrity,
        packageSha256,
        manifestSha256,
      });
      const sdk = await verifySdk(staged, cli.manifest);
      const provenancePath = join(temp, "provenance.json");
      await writeJson(provenancePath, {
        ...cli.identity,
        sdkVersion: sdk.version,
        sdkIntegrity: sdk.integrity,
      });
      // Publish the summary first so every visible SDK entry has a complete summary.
      await rename(provenancePath, cli.provenancePath);
      await publish(staged, dir);
    });
  }

  const sdk = await verifySdk(dir, cli.manifest);
  const provenance = readJson(cli.provenancePath);
  match("CLI provenance SDK version", sdk.version, provenance.sdkVersion);
  match("CLI provenance SDK integrity", sdk.integrity, provenance.sdkIntegrity);
  return sdk;
}

function checkRevision(path, expected) {
  match(
    "Bun reader --revision",
    expected,
    execFileSync(path, ["--revision"], { encoding: "utf8" }).trim(),
  );
}

export async function resolveReader(format, { label, stamp }) {
  const pin = readJson(new URL("../pins.json", import.meta.url))[format];
  if (!pin) {
    throw new Error(
      `AOT format ${format} has no pinned reader (${label}, stamp 0x${stamp.toString(16)}). See docs/claude-aot.md for adding a pin.`,
    );
  }
  const dir = join(cacheRoot, "bun", `format-${format}`);
  const path = join(dir, "bun");

  if (!existsSync(dir)) {
    await scratch(async (temp) => {
      const packageName = basename(pin.name);
      const url = `https://registry.npmjs.org/${pin.name}/-/${packageName}-${pin.version}.tgz`;
      const archive = await downloadArchive(
        url,
        temp,
        pin.integrity,
        pin.sha256,
      );
      const staged = join(temp, "reader");
      await mkdir(staged);
      const binary = join(staged, "bun");
      extractMember(archive, "package/bin/bun", binary);
      match("Bun reader binary SHA-256", pin.binarySha256, await hash(binary));
      await chmod(binary, 0o555);
      await writeJson(join(staged, "provenance.json"), pin);
      checkRevision(binary, pin.revision);
      await publish(staged, dir);
    });
  }
  match("cached reader binary SHA-256", pin.binarySha256, await hash(path));
  const provenance = readJson(join(dir, "provenance.json"));
  for (const [key, expected] of Object.entries(pin))
    match(`cached reader ${key}`, expected, provenance[key]);
  checkRevision(path, pin.revision);
  return { path, ...pin };
}
