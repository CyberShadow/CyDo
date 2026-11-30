import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const generator = fileURLToPath(new URL("./notes.mjs", import.meta.url));
const server = "https://github.example";
const repository = "owner/repo";
const webUrl = `${server}/${repository}`;
const targetTag = "v0.0.10";

function fixture(t, tag = targetTag) {
  const cwd = mkdtempSync(join(tmpdir(), "cydo-release-notes-"));
  t.after(() => rmSync(cwd, { force: true, recursive: true }));

  const git = (...args) =>
    execFileSync("git", args, { cwd, encoding: "utf8" }).trim();

  git("init", "--quiet", "--initial-branch=main");
  git("config", "user.name", "Release Notes Test");
  git("config", "user.email", "release-notes@example.invalid");
  git("config", "commit.gpgsign", "false");
  git("config", "tag.gpgSign", "false");

  function commit(subject) {
    git("add", "--all");
    git("commit", "--quiet", "--allow-empty", "-m", subject);
    return git("rev-parse", "HEAD");
  }

  function fragment(filename, markdown) {
    mkdirSync(join(cwd, "changelog.d"), { recursive: true });
    writeFileSync(join(cwd, "changelog.d", filename), markdown + "\n");
  }

  function generate() {
    const result = spawnSync(process.execPath, [generator, cwd, tag], {
      encoding: "utf8",
      env: {
        ...process.env,
        GITHUB_SERVER_URL: server,
        GITHUB_REPOSITORY: repository,
      },
    });
    assert.ifError(result.error);
    return result;
  }

  function notes() {
    const result = generate();
    assert.equal(result.status, 0, result.stderr);
    return result.stdout.trimEnd();
  }

  return { cwd, git, commit, fragment, generate, notes };
}

test("first release lists current fragments in filename order and ignores other files", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  fragment("20261129-1200-later.md", "Second change.");
  commit("feat: add the second change");
  fragment("20261128-1200-earlier.md", "First change.");
  fragment("README.md", "Ignore the directory readme.");
  fragment("20261128-1300-not-markdown.txt", "Ignore other extensions.");
  fragment("20261128-1400-removed.md", "Ignore this removed fragment.");
  commit("feat: add the first change");
  git("rm", "changelog.d/20261128-1400-removed.md");
  commit("chore: remove a fragment before the first release");
  git("tag", targetTag);

  assert.equal(
    notes(),
    "Initial release.\n\n## Changes\n\n- First change.\n- Second change.",
  );
});

test("release notes expand breaking guidance and nest optional Markdown details", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  const configSha = commit("feat: rename the configuration key");
  fragment(
    "20261128-1200-export.md",
    "Add report export.\n\nExport a **report**.\n\n- Choose CSV.\n- Choose JSON.",
  );
  fragment(
    "20261128-1300-config.md",
    `BREAKING: Rename the configuration key.\n\nReplace \`old_key\` with \`new_key\`.\n\nCommits: ${configSha}`,
  );
  commit("feat: prepare release");

  const markdown = notes();
  const sections = markdown.split("\n## Changes\n");
  assert.equal(
    sections[0].split("\n")[2],
    `- Rename the configuration key. (${configSha})`,
  );
  assert.match(sections[0], /^## ⚠ Breaking changes\n/);
  assert.match(sections[0], /Replace `old_key` with `new_key`\./);
  assert.doesNotMatch(sections[0], /BREAKING:|<details>|Commits:/);
  assert.match(
    sections[1] ?? "",
    /^\n- Add report export\.\n(?:[ \t]*\n)?( {2,})<details>\n(?:[ \t]*\n)?\1<summary>Details<\/summary>\n[ \t]*\n\1Export a \*\*report\*\*\.\n[ \t]*\n\1- Choose CSV\.\n\1- Choose JSON\.\n[ \t]*\n\1<\/details>/,
  );
});

test("explicit commit hashes and ranges resolve to full hashes that GitHub autolinks", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  const first = commit("feat: add report export");
  const last = commit("fix: preserve report headers");
  fragment(
    "20261129-1200-export.md",
    `Add report export.\n\nCommits: ${first.slice(0, 8)} ${first}..${last.slice(0, 8)}`,
  );
  writeFileSync(join(cwd, "README.md"), "Report export\n");
  commit("docs: document report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## Changes\n\n" +
      `- Add report export. (${first}, ${first}...${last})`,
  );
});

test("a fragment links to its adding commit when it also changes a path outside changelog.d", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  fragment("20261129-1200-export.md", "Add report export.");
  writeFileSync(join(cwd, "export.txt"), "Report export\n");
  const sha = commit("feat: add report export");
  fragment("20261129-1200-export.md", "Add CSV report export.");
  commit("docs: clarify report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## Changes\n\n" +
      `- Add CSV report export. (${sha})`,
  );
});

test("adding a fragment in a changelog-only commit produces no commit link", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  writeFileSync(join(cwd, "export.txt"), "Report export\n");
  commit("feat: add report export");
  fragment("20261129-1200-export.md", "Add report export.");
  commit("docs: record report export");

  assert.equal(notes(), "Initial release.\n\n## Changes\n\n- Add report export.");
});

function assertInvalidCommitRef({ commit, fragment, generate }, ref) {
  const filename = "20261129-1200-export.md";
  fragment(filename, `Add report export.\n\nCommits: ${ref}`);
  commit("docs: record report export");

  const result = generate();
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /invalid commit ref/i);
  assert.ok(result.stderr.includes(filename), result.stderr);
}

test("an explicit unknown commit hash fails generation", (t) => {
  assertInvalidCommitRef(fixture(t), "f".repeat(40));
});

test("a hex-named branch without a matching object ID fails generation", (t) => {
  const repo = fixture(t);
  const branch = "0000000000000000";
  repo.commit("feat: add report export");
  repo.git("branch", branch);
  assert.equal(repo.git("rev-parse", `--disambiguate=${branch}`), "");

  assertInvalidCommitRef(repo, branch);
});

test("an annotated tag object ID fails generation", (t) => {
  const repo = fixture(t);
  const commit = repo.commit("feat: add report export");
  repo.git("tag", "-a", "-m", "Export milestone", "export-milestone");
  const tag = repo.git("rev-parse", "export-milestone");

  assertInvalidCommitRef(repo, `${commit}..${tag}`);
});

test("an explicit unreachable commit hash fails generation", (t) => {
  const repo = fixture(t);
  const { git, commit } = repo;
  commit("chore: common history");
  git("switch", "--quiet", "-c", "other");
  const other = commit("feat: add report export elsewhere");
  git("switch", "--quiet", "main");

  assertInvalidCommitRef(repo, other);
});

test("a malformed Commits trailer fails generation", (t) => {
  const { commit, fragment, generate } = fixture(t);
  const filename = "20261129-1200-export.md";
  fragment(filename, "Add report export.\n\nCommits:");
  commit("docs: record report export");

  const result = generate();
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /malformed Commits: trailer/i);
  assert.ok(result.stderr.includes(filename), result.stderr);
});

test("a breaking fragment requires migration guidance", (t) => {
  const { commit, fragment, generate } = fixture(t);
  fragment("20261128-1300-config.md", "BREAKING: Rename the configuration key.\n\n  ");
  commit("feat: rename a configuration key");
  const result = generate();
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /breaking|20261128-1300-config\.md/i);
});

test("fallback groups full feat and fix subjects with their commit hashes, excluding test scope", (t) => {
  const { git, commit, notes } = fixture(t);
  commit("feat: feature from an earlier release");
  git("tag", "v0.0.9");
  const feature = "feat(export): add CSV reports";
  const fix = "fix: update <https://example.com> with `items[0]`, *stars*, _underscores_ & [brackets]";
  const featureSha = commit(feature);
  const fixSha = commit(fix);
  commit("feat(test): add test support");
  commit("fix(test): repair a fixture");
  commit("docs: describe report export");
  commit("prefix feat: malformed conventional subject");

  const lines = notes().split("\n").filter(Boolean);
  const compare = `**Full Changelog**: [v0.0.9...${targetTag}](${webUrl}/compare/v0.0.9...${targetTag})`;
  assert.deepEqual(lines, [
    "## Features",
    String.raw`- feat\(export\)\: add CSV reports (${featureSha})`,
    "## Fixes",
    "- fix\\: update \\<https\\:\\/\\/example\\.com\\> with \\`items\\[0\\]\\`" +
      `\\, \\*stars\\*\\, \\_underscores\\_ \\& \\[brackets\\] (${fixSha})`,
    compare,
  ]);
});

test("renaming or deleting existing fragments does not suppress fallback", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  const renamed = "changelog.d/20261128-0900-old-name.md";
  const deleted = "changelog.d/20261128-0901-deleted.md";
  fragment("20261128-0900-old-name.md", "An already released change.");
  fragment("20261128-0901-deleted.md", "Another already released change.");
  commit("chore: previous release");
  git("tag", "v0.0.9");
  git("mv", renamed, "changelog.d/20261129-0900-new-name.md");
  git("rm", deleted);
  const subject = "fix: correct report output";
  const sha = commit(subject);

  const markdown = notes();
  assert.ok(markdown.includes(String.raw`- fix\: correct report output (${sha})`), markdown);
  assert.doesNotMatch(markdown, /^## Changes$|already released change/m);
});

test("compare link uses the highest reachable release tag other than the target", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: common history");
  git("switch", "--quiet", "-c", "other");
  commit("chore: unrelated release");
  git("tag", "v0.0.99");
  git("switch", "--quiet", "main");
  commit("chore: previous release");
  git("tag", "v0.0.9");
  commit("chore: add a lower version tag closer to HEAD");
  git("tag", "v0.0.8");
  git("tag", "v1.0.0");
  fragment("20261129-1200-export.md", "Add report export.");
  commit("feat: export reports");
  git("tag", targetTag);

  assert.equal(
    notes().split("\n").at(-1),
    "**Full Changelog**: [v0.0.9...v0.0.10](https://github.example/owner/repo/compare/v0.0.9...v0.0.10)",
  );
});

test("a released fragment stays excluded after a rename followed by a rewrite", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  fragment("20261128-0900-original.md", "An already released change.");
  commit("chore: previous release");
  git("tag", "v0.0.9");

  const revised = "20261129-0900-revised.md";
  git("mv", "changelog.d/20261128-0900-original.md", `changelog.d/${revised}`);
  commit("chore: rename the fragment");
  fragment(revised, "BREAKING: Rewrite the old summary.");
  const subject = "fix: preserve report headers";
  const sha = commit(subject);

  const markdown = notes();
  assert.ok(markdown.includes(String.raw`- fix\: preserve report headers (${sha})`));
  assert.doesNotMatch(markdown, /Rewrite the old summary/);
});

test("a new fragment survives a later deletion of a released fragment with identical text", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  const summary = "Improve report output.";
  fragment("20261128-0900-original.md", summary);
  commit("chore: previous release");
  git("tag", "v0.0.9");

  fragment("20261129-0900-new.md", summary);
  commit("feat: improve report output");
  git("rm", "changelog.d/20261128-0900-original.md");
  commit("chore: delete the released fragment");

  assert.match(notes(), /^## Changes\n\n- Improve report output\./);
});

test("a new fragment renamed within the range is sorted by its final filename", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");

  fragment("20261129-0900-original.md", "Rename this fragment.");
  fragment("20261129-1000-other.md", "Keep this fragment.");
  commit("feat: add both fragments");
  git("mv", "changelog.d/20261129-0900-original.md", "changelog.d/20261129-1100-final.md");
  commit("chore: rename the new fragment");

  assert.match(notes(), /^## Changes\n\n- Keep this fragment\.\n- Rename this fragment\./);
});

test("reachable release tags are sorted by numeric version", (t) => {
  const { git, commit, fragment, notes } = fixture(t, "v0.0.11");
  commit("chore: previous release");
  git("tag", "v0.0.10");
  commit("chore: add a lower version tag closer to HEAD");
  git("tag", "v0.0.9");
  fragment("20261129-1200-export.md", "Add report export.");
  commit("feat: export reports");

  assert.equal(
    notes().split("\n").at(-1),
    "**Full Changelog**: [v0.0.10...v0.0.11](https://github.example/owner/repo/compare/v0.0.10...v0.0.11)",
  );
});

test("an in-range draft counts when renamed to a fragment", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  fragment("export-draft.txt", "Add report export.");
  commit("feat: draft export notes");
  git("mv", "changelog.d/export-draft.txt", "changelog.d/20261130-0900-export.md");
  commit("chore: finalize the fragment filename");

  assert.match(notes(), /^## Changes\n\n- Add report export\./);
});

test("a draft present at the previous tag stays excluded when renamed to a fragment", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  fragment("export-draft.txt", "An existing draft.");
  commit("chore: previous release");
  git("tag", "v0.0.9");
  git("mv", "changelog.d/export-draft.txt", "changelog.d/20261130-0900-export.md");
  const subject = "fix: preserve report headers";
  const sha = commit(subject);

  const markdown = notes();
  assert.match(markdown, /^## Fixes\n/);
  assert.ok(markdown.includes(String.raw`- fix\: preserve report headers (${sha})`));
  assert.doesNotMatch(markdown, /An existing draft/);
});

test("a merge includes side-branch additions after the selected tag", (t) => {
  const { git, commit, fragment, notes } = fixture(t, "v0.0.11");
  commit("chore: common history");
  git("switch", "--quiet", "-c", "topic");
  fragment("20261130-0900-released.md", "An already released change.");
  commit("feat: add the first change");
  git("tag", "v0.0.10");
  fragment("20261130-1000-new.md", "A new change.");
  fragment("20261130-1030-discarded.md", "Discarded at merge.");
  commit("feat: add changes after the release");

  git("switch", "--quiet", "main");
  git("merge", "--quiet", "--no-ff", "--no-commit", "topic");
  git("rm", "-f", "changelog.d/20261130-1030-discarded.md");
  fragment("20261130-1100-merge.md", "Added by the merge itself.");
  commit("chore: merge topic");

  assert.equal(
    notes(),
    "## Changes\n\n- A new change.\n\n" +
      "**Full Changelog**: [v0.0.10...v0.0.11](https://github.example/owner/repo/compare/v0.0.10...v0.0.11)",
  );
});

test("Git output larger than one MiB still yields release notes", (t) => {
  const { cwd, git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  const prefix = "x".repeat(240);
  for (let i = 0; i < 4400; i++) {
    writeFileSync(join(cwd, prefix + i), "");
  }
  fragment("20261130-1000-import.md", "Document the bulk import.");
  commit("feat: import files");

  assert.match(notes(), /^## Changes\n\n- Document the bulk import\./);
});
