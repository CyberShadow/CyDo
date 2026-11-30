import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const categories = new Map([
  ["breaking", { heading: "⚠️ Breaking changes", entries: [] }],
  ["highlight", { heading: "🌟 Highlights", entries: [] }],
  ["new", { heading: "✨ New", entries: [] }],
  ["improved", { heading: "🔧 Improved", entries: [] }],
  ["fixed", { heading: "🐛 Fixed", entries: [] }],
]);
const fragmentPath = /^changelog\.d\/([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})-[a-z0-9]+(?:-[a-z0-9]+)*\.([a-z]+)\.md$/;

function fragmentCategory(path) {
  const match = fragmentPath.exec(path);
  if (!match || match[0] !== path) throw new Error(`${path}: invalid fragment filename`);
  const [, year, month, day, hour, minute, category] = match;
  const timestamp = `${year}-${month}-${day}T${hour}:${minute}:00.000Z`;
  const date = new Date(timestamp);
  if (Number.isNaN(date.getTime()) || date.toISOString() !== timestamp) {
    throw new Error(`${path}: invalid fragment filename (invalid UTC timestamp)`);
  }
  if (!categories.has(category)) throw new Error(`${path}: unknown category ${category}`);
  return category;
}

// Match these together so a code span protects its contents, but a backtick
// inside a tag or autolink cannot disguise that markup as a code span.
const headlineMarkup = new RegExp([
  /(?<!`)`[^`]+`(?!`)/.source,
  /<[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*>/.source,
  /<[A-Za-z/!?]/.source,
  /&(?:[A-Za-z][A-Za-z0-9]{0,31}|#[0-9]{1,7}|#[xX][0-9A-Fa-f]{1,6});/.source,
  /[`*_\[\]\\~]/.source,
].map((pattern) => `(?:${pattern})`).join("|"), "g");

function escapeHtml(text) {
  return text.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
}

function renderSummary(summary, path) {
  if (/^(?:#{1,6}(?:\s|$)|>|[-+](?:\s|$)|\d{1,9}[.)](?:\s|$)|-{3,}$)/.test(summary)) {
    throw new Error(`${path}: unsupported Markdown in summary`);
  }

  let html = "";
  let cursor = 0;
  for (const { 0: token, index } of summary.matchAll(headlineMarkup)) {
    if (!token.startsWith("`") || token.length === 1) {
      throw new Error(`${path}: unsupported Markdown in summary`);
    }
    html += escapeHtml(summary.slice(cursor, index)) + `<code>${escapeHtml(token.slice(1, -1))}</code>`;
    cursor = index + token.length;
  }
  return html + escapeHtml(summary.slice(cursor));
}

const hash = "[0-9a-fA-F]{4,64}";
const trailerPattern = new RegExp(`^Commits:[ \t]+(${hash}(?:\\.\\.${hash})?)(?:[ \t]+${hash}(?:\\.\\.${hash})?)*$`);

function validateFragment(path, read) {
  const category = fragmentCategory(path);
  const content = read().replace(/\r\n?/g, "\n");
  const [firstLine, ...body] = content.trimEnd().split("\n");
  const summary = firstLine.trim();
  if (!summary) {
    throw new Error(`${path} requires a summary`);
  }
  let refs;
  const trailer = body.at(-1);
  if (trailer?.startsWith("Commits:")) {
    if (!trailerPattern.test(trailer)) {
      throw new Error(`${path}: malformed Commits: trailer`);
    }
    body.pop();
    refs = trailer.slice("Commits:".length).trim().split(/\s+/);
  }
  const description = body.join("\n").trimEnd();
  if (!description) throw new Error(`${path} requires a description`);
  if (!/^\s*\n/.test(description)) {
    throw new Error(`${path} requires a blank line before its description`);
  }
  const markdown = description.replace(/^(?:[^\S\n]*\n)+/, "");
  const headline = renderSummary(summary, path);
  return { category, headline, markdown, refs };
}

const [cwd, targetTag] = process.argv.slice(2);
if (cwd === "--check" && targetTag) {
  for (const entry of readdirSync(targetTag, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const path = `changelog.d/${entry.name}`;
    if (!entry.isFile()) throw new Error(`${path}: expected a fragment file`);
    validateFragment(path, () => readFileSync(join(targetTag, entry.name), "utf8"));
  }
  process.exit(0);
}

const releaseTag = /^v0\.0\.(0|[1-9][0-9]*)$/;
if (!cwd || !releaseTag.test(targetTag)) {
  throw new Error("Usage: node notes.mjs <git repo> <v0.0.N> | --check <changelog dir>");
}

const git = (...args) => execFileSync("git", args, { cwd, encoding: "utf8", maxBuffer: Infinity });
const previousTag = git("tag", "--merged", "HEAD", "--sort=-version:refname")
  .split("\n")
  .find((tag) => releaseTag.test(tag) && tag !== targetTag);
const range = previousTag ? `${previousTag}..HEAD` : "HEAD";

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
  .filter(Boolean)
  .sort();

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

for (const path of fragments) {
  const { category, headline, markdown, refs } = validateFragment(path, () => git("show", `HEAD:${path}`));
  let links = refs?.map((ref) => referenceLink(ref, path));
  if (previousTag && !added.has(path)) continue;

  links ??= automaticLinks(path);
  const section = categories.get(category);
  const references = links.length ? ` (${links.join(", ")})` : "";
  const open = category === "breaking" ? " open" : "";
  // A list item holding <details>; the empty paragraph gives the body its top margin.
  const indented = `${markdown}\n\n</details>`.replace(/^(?=.)/gm, "  ");
  section.entries.push(`- <details${open}><summary>${headline}${references}</summary><p></p>\n\n${indented}`);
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
for (const { heading, entries } of categories.values()) {
  if (entries.length) sections.push(`## ${heading}\n\n${entries.join("\n\n")}`);
}

if (![...categories.values()].some(({ entries }) => entries.length)) {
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
