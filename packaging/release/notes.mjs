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

function fragmentCommits(range) {
  // Follow individual commits in the range. Merge commits contribute no changes.
  const entries = git(
    "log", "--no-merges", "--topo-order", "--reverse", "--format=%x00%H",
    "--name-status", "-z", "--find-renames", "-l0", "--diff-filter=ARD", range,
  ).split("\0");
  entries.pop();

  const added = new Map();
  let commit;
  for (let i = 0; i < entries.length;) {
    const status = entries[i++].replace(/^\n/, "");
    if (!status) {
      commit = entries[i++];
      continue;
    }
    const path = entries[i++];
    if (status === "A") added.set(path, commit);
    if (status === "D") added.delete(path);
    if (status.startsWith("R")) {
      const destination = entries[i++];
      if (added.has(path)) {
        added.set(destination, added.get(path));
        added.delete(path);
      }
    }
  }
  return added;
}

const added = fragmentCommits(range);
const fragments = git("ls-tree", "-r", "--name-only", "-z", "HEAD", "--", "changelog.d")
  .split("\0")
  .filter((path) => fragmentPath.test(path) && (!previousTag || added.has(path)))
  .sort();

function indent(markdown) {
  return markdown.replace(/^(?=.)/gm, "  ");
}

const hash = "[0-9a-fA-F]{4,64}";
const trailerPattern = new RegExp(`^Commits:[ \t]+(${hash}(?:\\.\\.${hash})?)(?:[ \t]+${hash}(?:\\.\\.${hash})?)*$`);

function resolveCommit(ref, path) {
  const [sha, other] = git("rev-parse", `--disambiguate=${ref}`).trimEnd().split("\n");
  const invalid = new Error(`${path}: invalid commit ref ${ref}`);
  if (!sha || other || git("cat-file", "-t", sha).trimEnd() !== "commit") {
    throw invalid;
  }
  try {
    git("merge-base", "--is-ancestor", sha, "HEAD");
  } catch {
    throw invalid;
  }
  return sha;
}

// GitHub autolinks full commit hashes and `A...B` ranges in release notes.
function referenceLink(ref, path) {
  return ref.split("..").map((hash) => resolveCommit(hash, path)).join("...");
}

function automaticLinks(path) {
  const sha = added.get(path);
  if (!sha) return [];
  const paths = git("diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", sha)
    .split("\0");
  return paths.some((path) => path && !path.startsWith("changelog.d/")) ? [sha] : [];
}

const breaking = [];
const changes = [];
for (const path of fragments) {
  const content = git("show", `HEAD:${path}`).replaceAll("\r\n", "\n");
  const [firstLine, ...body] = content.trimEnd().split("\n");
  const isBreaking = firstLine.startsWith("BREAKING:");
  const summary = (isBreaking ? firstLine.slice("BREAKING:".length) : firstLine).trim();
  if (!summary) {
    throw new Error(`${path} requires a summary`);
  }
  let links;
  const trailer = body.at(-1);
  if (trailer?.startsWith("Commits:")) {
    if (!trailerPattern.test(trailer)) {
      throw new Error(`${path}: malformed Commits: trailer`);
    }
    body.pop();
    links = trailer.slice("Commits:".length).trim().split(/\s+/).map((ref) => referenceLink(ref, path));
  } else {
    links = automaticLinks(path);
  }
  const bullet = `- ${summary}${links.length ? ` (${links.join(", ")})` : ""}`;
  const description = body.join("\n").trimEnd();
  if (description && !/^\s*\n/.test(description)) {
    throw new Error(`${path} requires a blank line before its description`);
  }
  const markdown = description.replace(/^(?:[^\S\n]*\n)+/, "");
  if (isBreaking && !markdown) {
    throw new Error(`${path}: BREAKING fragments require a description explaining what users must do`);
  }
  if (isBreaking) {
    breaking.push(`${bullet}\n\n${indent(markdown)}`);
  } else {
    const details = markdown ? `\n\n${indent(`<details>\n<summary>Details</summary>\n\n${markdown}\n\n</details>`)}` : "";
    changes.push(`${bullet}${details}`);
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
      commits[type[1]].push(`- ${label} (${sha})`);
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
