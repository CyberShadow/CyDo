import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  closeSync,
  createReadStream,
  createWriteStream,
  openSync,
  readFileSync,
} from "node:fs";
import { mkdir, mkdtemp, rename, rm } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { pipeline } from "node:stream/promises";

export const cacheRoot = resolve(
  process.env.CYDO_CLAUDE_AOT_CACHE ||
    join(
      process.env.XDG_CACHE_HOME || join(homedir(), ".cache"),
      "cydo-claude-aot",
    ),
);

export function match(label, expected, actual) {
  if (actual === undefined || actual !== expected) {
    throw new Error(`${label}: expected ${expected}, actual ${actual}`);
  }
}

export function readJson(path) {
  return JSON.parse(readFileSync(path, "utf8"));
}

export async function scratch(run) {
  await mkdir(cacheRoot, { recursive: true, mode: 0o700 });
  const dir = await mkdtemp(join(cacheRoot, ".temp-"));
  try {
    return await run(dir);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

export async function publish(source, destination) {
  await mkdir(dirname(destination), { recursive: true });
  try {
    await rename(source, destination);
  } catch (error) {
    // Another process published the same directory first. The caller verifies the winner.
    if (error.code !== "ENOTEMPTY" && error.code !== "EEXIST") throw error;
  }
}

async function request(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url}: HTTP ${response.status}`);
  return response;
}

export async function fetchJson(url) {
  return (await request(url)).json();
}

export function packument(name) {
  return fetchJson(`https://registry.npmjs.org/${encodeURIComponent(name)}`);
}

export async function hash(path, algorithm = "sha256", encoding = "hex") {
  const digest = createHash(algorithm);
  for await (const chunk of createReadStream(path)) digest.update(chunk);
  return digest.digest(encoding);
}

export async function downloadArchive(url, dir, integrity, sha256) {
  const archive = join(dir, "archive.tgz");
  await pipeline(
    (await request(url)).body,
    createWriteStream(archive, { flags: "wx" }),
  );
  match(
    `${url} integrity`,
    integrity,
    `sha512-${await hash(archive, "sha512", "base64")}`,
  );
  if (sha256 !== undefined)
    match(`${url} SHA-256`, sha256, await hash(archive));
  return archive;
}

export function archiveMembers(archive) {
  return execFileSync("tar", ["-tzf", archive], { encoding: "utf8" })
    .trimEnd()
    .split("\n");
}

export function extractMember(archive, member, destination) {
  // Stream to a path chosen by us, so archive paths, links and modes cannot be installed.
  const fd = openSync(destination, "wx", 0o644);
  try {
    execFileSync("tar", ["-xOzf", archive, "--occurrence=1", "--", member], {
      stdio: ["ignore", fd, "pipe"],
    });
  } finally {
    closeSync(fd);
  }
}
