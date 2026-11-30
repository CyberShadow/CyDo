import { execFileSync } from "node:child_process";

const [cwd, targetTag] = process.argv.slice(2);
const releaseTag = /^v0\.0\.(0|[1-9][0-9]*)$/;
if (!cwd || !releaseTag.test(targetTag)) {
  throw new Error("Usage: node notes.mjs <git repo> <v0.0.N>");
}

const git = (...args) => execFileSync("git", args, { cwd, encoding: "utf8", maxBuffer: Infinity });
const previousTag = git("tag", "--merged", "HEAD", "--sort=-version:refname")
  .split("\n")
  .find((tag) => releaseTag.test(tag) && tag !== targetTag);
const range = previousTag ? `${previousTag}..HEAD` : "HEAD";

const fragmentPath = /^changelog\.d\/[0-9]{8}-[0-9]{4}-[^/:]+\.md$/;

function addedPaths(range) {
  // Follow individual commits in the range. Merge commits contribute no changes.
  const entries = git(
    "log", "--no-merges", "--topo-order", "--reverse", "--format=",
    "--name-status", "-z", "--find-renames", "-l0", "--diff-filter=ARD", range,
  ).split("\0");
  entries.pop();

  const added = new Set();
  for (let i = 0; i < entries.length;) {
    const status = entries[i++];
    const path = entries[i++];
    if (status === "A") added.add(path);
    if (status === "D") added.delete(path);
    if (status.startsWith("R")) {
      const destination = entries[i++];
      if (added.delete(path)) added.add(destination);
    }
  }
  return added;
}

const added = previousTag ? addedPaths(range) : null;
const fragments = git("ls-tree", "-r", "--name-only", "-z", "HEAD", "--", "changelog.d")
  .split("\0")
  .filter((path) => fragmentPath.test(path) && (!added || added.has(path)))
  .sort();

function indent(markdown) {
  return markdown.replace(/^(?=.)/gm, "  ");
}

const breaking = [];
const changes = [];
for (const path of fragments) {
  const content = git("show", `HEAD:${path}`).replaceAll("\r\n", "\n");
  const [firstLine, ...body] = content.split("\n");
  const isBreaking = firstLine.startsWith("BREAKING:");
  const summary = (isBreaking ? firstLine.slice("BREAKING:".length) : firstLine).trim();
  if (!summary) {
    throw new Error(`${path} requires a summary`);
  }
  const description = body.join("\n").trimEnd();
  if (description && !/^\s*\n/.test(description)) {
    throw new Error(`${path} requires a blank line before its description`);
  }
  const markdown = description.replace(/^(?:[^\S\n]*\n)+/, "");
  if (isBreaking && !markdown) {
    throw new Error(`${path}: BREAKING fragments require a description explaining what users must do`);
  }
  if (isBreaking) {
    breaking.push(`- ${summary}\n\n${indent(markdown)}`);
  } else {
    const details = markdown ? `\n\n${indent(`<details>\n<summary>Details</summary>\n\n${markdown}\n\n</details>`)}` : "";
    changes.push(`- ${summary}${details}`);
  }
}

function repositoryUrl() {
  const { GITHUB_SERVER_URL, GITHUB_REPOSITORY } = process.env;
  if (!GITHUB_SERVER_URL || !GITHUB_REPOSITORY) {
    throw new Error("Set GITHUB_SERVER_URL and GITHUB_REPOSITORY to generate release links");
  }
  return `${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}`;
}

const sections = [];
if (!previousTag) sections.push("Initial release.");
if (breaking.length) sections.push(`## ⚠ Breaking changes\n\n${breaking.join("\n\n")}`);
if (changes.length) sections.push(`## Changes\n\n${changes.join("\n")}`);

if (!fragments.length) {
  const commits = { feat: [], fix: [] };
  for (const line of git("log", "--format=%H%x09%s", range).trimEnd().split("\n")) {
    const separator = line.indexOf("\t");
    const subject = line.slice(separator + 1);
    const type = /^(feat|fix)(?:\(([^)]+)\))?!?: /.exec(subject);
    if (type && type[2] !== "test") {
      const sha = line.slice(0, separator);
      // Escape all ASCII punctuation so Markdown renders the subject literally.
      const label = subject.replace(/[!-/:-@\[-`{-~]/g, "\\$&");
      commits[type[1]].push(`- [${label}](${repositoryUrl()}/commit/${sha})`);
    }
  }
  if (commits.feat.length) sections.push(`## Features\n\n${commits.feat.join("\n")}`);
  if (commits.fix.length) sections.push(`## Fixes\n\n${commits.fix.join("\n")}`);
  if (!commits.feat.length && !commits.fix.length) sections.push("No user-visible changes recorded.");
}

if (previousTag) {
  const comparison = `${previousTag}...${targetTag}`;
  sections.push(`**Full Changelog**: [${comparison}](${repositoryUrl()}/compare/${comparison})`);
}

process.stdout.write(sections.join("\n\n") + "\n");
