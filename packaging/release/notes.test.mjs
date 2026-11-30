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
const exportFilename = "20261129-1200-export.new.md";
const exportFragment = "Add report export.\n\nDownload reports from the Reports page.";

function fragmentFixture(t) {
  const cwd = mkdtempSync(join(tmpdir(), "cydo-release-notes-"));
  t.after(() => rmSync(cwd, { force: true, recursive: true }));
  const directory = join(cwd, "changelog.d");

  function fragment(filename, markdown) {
    mkdirSync(directory, { recursive: true });
    writeFileSync(join(directory, filename), markdown + "\n");
  }

  function check() {
    const result = spawnSync(process.execPath, [generator, "--check", directory], {
      cwd,
      encoding: "utf8",
    });
    assert.ifError(result.error);
    return result;
  }

  return { cwd, fragment, check };
}

function fixture(t, tag = targetTag) {
  const { cwd, fragment } = fragmentFixture(t);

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

test("fragment check accepts valid fragments with unresolved hashes and ranges outside Git", (t) => {
  const { fragment, check } = fragmentFixture(t);
  fragment(exportFilename, exportFragment);
  fragment(
    "20240229-2359-report-command.improved.md",
    "Run `export_report` for CSV.\n\nChoose **CSV**.\n\nCommits: aBcD 1234..5678",
  );

  const result = check();
  assert.equal(result.status, 0, result.stderr);
});

test("first release lists current fragments in filename order and excludes deleted files", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  fragment("20261129-1200-later.new.md", "Second change.\n\nChoose JSON for reports.");
  commit("feat: add the second change");
  fragment("20261128-1200-earlier.new.md", "First change.\n\nChoose CSV for reports.");
  fragment("20261128-1400-removed.new.md", "Ignore this removed fragment.\n\nThis change was withdrawn.");
  commit("feat: add the first change");
  git("rm", "changelog.d/20261128-1400-removed.new.md");
  commit("chore: remove a fragment before the first release");
  git("tag", targetTag);

  assert.equal(
    notes(),
    "Initial release.\n\n## ✨ New\n\n" +
      "- <details><summary>First change.</summary><p></p>\n\n  Choose CSV for reports.\n\n  </details>\n\n" +
      "- <details><summary>Second change.</summary><p></p>\n\n  Choose JSON for reports.\n\n  </details>",
  );
});

test("release notes use category order and expand breaking guidance", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  const configSha = commit("feat: rename the configuration key");
  fragment("20261128-0900-headers.fixed.md", "Preserve report headers.\n\nCSV includes every header.");
  fragment("20261128-1000-totals.improved.md", "Show report totals.\n\nTotals appear below the report.");
  fragment(
    "20261128-1100-export.new.md",
    "Add report export.\n\nExport a **report**.\n\n- Choose CSV.\n- Choose JSON.",
  );
  fragment("20261128-1200-reports.highlight.md", "Browse reports.\n\nOpen the Reports page.");
  fragment(
    "20261128-1300-config.breaking.md",
    `Rename the configuration key.\n\nReplace \`old_key\` with \`new_key\`.\n\nCommits: ${configSha}`,
  );
  commit("feat: prepare release");

  assert.equal(
    notes(),
    [
      "## ⚠️ Breaking changes",
      `- <details open><summary>Rename the configuration key. (${configSha})</summary><p></p>\n\n  Replace \`old_key\` with \`new_key\`.\n\n  </details>`,
      "## 🌟 Highlights",
      "- <details><summary>Browse reports.</summary><p></p>\n\n  Open the Reports page.\n\n  </details>",
      "## ✨ New",
      "- <details><summary>Add report export.</summary><p></p>\n\n  Export a **report**.\n\n  - Choose CSV.\n  - Choose JSON.\n\n  </details>",
      "## 🔧 Improved",
      "- <details><summary>Show report totals.</summary><p></p>\n\n  Totals appear below the report.\n\n  </details>",
      "## 🐛 Fixed",
      "- <details><summary>Preserve report headers.</summary><p></p>\n\n  CSV includes every header.\n\n  </details>",
      `**Full Changelog**: [v0.0.9...${targetTag}](${webUrl}/compare/v0.0.9...${targetTag})`,
    ].join("\n\n"),
  );
});

test("fragment headlines escape HTML and render inline code", (t) => {
  const { commit, fragment, notes } = fixture(t);
  fragment(
    "20261128-1200-export.new.md",
    "Export CSV & JSON for x < y and y > z with `export_report*` and `<user@host> &amp; <tag>`.\n\nOpen the Reports page.",
  );
  commit("docs: record report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## ✨ New\n\n" +
      "- <details><summary>Export CSV &amp; JSON for x &lt; y and y &gt; z with " +
      "<code>export_report*</code> and <code>&lt;user@host&gt; &amp;amp; &lt;tag&gt;</code>.</summary><p></p>\n\n  " +
      "Open the Reports page.\n\n  </details>",
  );
});

test("explicit commit hashes and ranges resolve to full hashes that GitHub autolinks", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  const first = commit("feat: add report export");
  const last = commit("fix: preserve report headers");
  fragment(
    exportFilename,
    `${exportFragment}\n\nCommits: ${first.slice(0, 8)} ${first}..${last.slice(0, 8)}`,
  );
  writeFileSync(join(cwd, "README.md"), "Report export\n");
  commit("docs: document report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## ✨ New\n\n" +
      `- <details><summary>Add report export. (${first}, ${first}...${last})</summary><p></p>\n\n  ` +
      "Download reports from the Reports page.\n\n  </details>",
  );
});

test("a fragment links to its adding commit when it also changes a path outside changelog.d", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  fragment(exportFilename, exportFragment);
  writeFileSync(join(cwd, "export.txt"), "Report export\n");
  const sha = commit("feat: add report export");
  fragment(exportFilename, "Add CSV report export.\n\nChoose CSV on the Reports page.");
  commit("docs: clarify report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## ✨ New\n\n" +
      `- <details><summary>Add CSV report export. (${sha})</summary><p></p>\n\n  ` +
      "Choose CSV on the Reports page.\n\n  </details>",
  );
});

test("adding a fragment in a changelog-only commit produces no commit link", (t) => {
  const { cwd, commit, fragment, notes } = fixture(t);
  writeFileSync(join(cwd, "export.txt"), "Report export\n");
  commit("feat: add report export");
  fragment(exportFilename, exportFragment);
  commit("docs: record report export");

  assert.equal(
    notes(),
    "Initial release.\n\n## ✨ New\n\n" +
      "- <details><summary>Add report export.</summary><p></p>\n\n  Download reports from the Reports page.\n\n  </details>",
  );
});

function assertInvalidCommitRef({ commit, fragment, generate }, ref) {
  const filename = exportFilename;
  fragment(filename, `${exportFragment}\n\nCommits: ${ref}`);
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

for (const [name, filename, markdown, error] of [
  ["missing category", "20261129-1200-export.md", exportFragment, /invalid fragment filename/i],
  ["short date", "2026119-1200-export.new.md", exportFragment, /invalid fragment filename/i],
  ["impossible date", "20260230-1200-export.new.md", exportFragment, /invalid fragment filename/i],
  ["wrong extension", "20261129-1200-export.new.txt", exportFragment, /invalid fragment filename/i],
  ["unrecognized file", "README.md", exportFragment, /invalid fragment filename/i],
  ["malformed timestamp", "20261129-120-export.new.md", exportFragment, /invalid fragment filename/i],
  ["unknown category", "20261129-1200-export.security.md", exportFragment, /unknown category/i],
  ["missing summary", exportFilename, "\n\nOpen Reports.", /requires a summary/i],
  ["missing description", exportFilename, "Add report export.", /requires a description/i],
  [
    "a trailer without a description",
    exportFilename,
    "Add report export.\n\nCommits: abcd",
    /requires a description/i,
  ],
  ...["", " main", " abcd...ef01"].map((refs) => [
    `a malformed Commits trailer (Commits:${refs})`,
    exportFilename,
    `${exportFragment}\n\nCommits:${refs}`,
    /malformed Commits: trailer/i,
  ]),
  [
    "blank breaking description",
    "20261128-1300-config.breaking.md",
    "Rename the configuration key.\n\n  ",
    /requires a description/i,
  ],
  [
    "description without a blank separator",
    exportFilename,
    "Add report export.\nDownload reports from the Reports page.",
    /requires a blank line before its description/i,
  ],
  ...[
    "Export *reports*.",
    "Export _reports_.",
    "Export [reports](https://example.com).",
    "Open <https://example.com>.",
    "Contact <user@host>.",
    "Open <https://example.com/`report`>.",
    "Export <b title='`report`'>reports</b>.",
    "Export <!-- hidden --> reports.",
    "Export <span\ftitle=x>.",
    "Export <placeholder.",
    "Export </.",
    "Export <!.",
    "Export <?.",
    "Export ``report``.",
    "Export `a``b`.",
    'Export <b title="x < y">.',
    String.raw`Export \*reports.`,
    "Export ~~reports~~.",
    "Export &amp; archive.",
    "Export &#38; archive.",
    "Export &#x26; archive.",
  ].map(
    (headline) => [
      `unsupported headline Markdown (${headline})`,
      exportFilename,
      `${headline}\n\nDownload reports from the Reports page.`,
      /unsupported Markdown in summary/i,
    ],
  ),
]) {
  function assertInvalidFragment(result) {
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
    assert.ok(result.stderr.includes(`changelog.d/${filename}`), result.stderr);
  }

  test(`release notes reject ${name}`, (t) => {
    const { commit, fragment, generate } = fixture(t);
    fragment(filename, markdown);
    commit("docs: record a release note");

    assertInvalidFragment(generate());
  });

  test(`fragment check rejects ${name}`, (t) => {
    const { fragment, check } = fragmentFixture(t);
    fragment(filename, markdown);
    assertInvalidFragment(check());
  });
}

test("a malformed filename at the previous tag fails before release filtering", (t) => {
  const { git, commit, fragment, generate } = fixture(t);
  const filename = "2026119-1200-export.new.md";
  fragment(filename, exportFragment);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  commit("feat: prepare release");

  const result = generate();
  assert.notEqual(result.status, 0);
  assert.ok(result.stderr.includes(`changelog.d/${filename}: invalid fragment filename`));
});

for (const [name, markdown, error] of [
  ["headline", "Add *export*.\n\nOpen Reports.", "unsupported Markdown in summary"],
  ["body", "Add report export.", "requires a description"],
  ["trailer", `${exportFragment}\n\nCommits: invalid`, "malformed Commits: trailer"],
  ["commit reference", `${exportFragment}\n\nCommits: ${"f".repeat(40)}`, "invalid commit ref"],
]) {
  test(`release notes validate the ${name} of a previously released fragment`, (t) => {
    const { git, commit, fragment, generate } = fixture(t);
    fragment(exportFilename, exportFragment);
    commit("chore: previous release");
    git("tag", "v0.0.9");
    fragment(exportFilename, markdown);
    commit("chore: edit the released fragment");

    const result = generate();
    assert.notEqual(result.status, 0);
    assert.ok(result.stderr.includes(`changelog.d/${exportFilename}`));
    assert.ok(result.stderr.includes(error));
  });
}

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
  const renamed = "changelog.d/20261128-0900-old-name.new.md";
  const deleted = "changelog.d/20261128-0901-deleted.new.md";
  fragment("20261128-0900-old-name.new.md", "An already released change.\n\nReports include headers.");
  fragment("20261128-0901-deleted.new.md", "Another already released change.\n\nReports include totals.");
  commit("chore: previous release");
  git("tag", "v0.0.9");
  git("mv", renamed, "changelog.d/20261129-0900-new-name.new.md");
  git("rm", deleted);
  const subject = "fix: correct report output";
  const sha = commit(subject);

  const markdown = notes();
  assert.ok(markdown.includes(String.raw`- fix\: correct report output (${sha})`), markdown);
  assert.doesNotMatch(markdown, /^## ✨ New$|already released change/m);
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
  fragment(exportFilename, exportFragment);
  commit("feat: export reports");
  git("tag", targetTag);

  assert.equal(
    notes().split("\n").at(-1),
    "**Full Changelog**: [v0.0.9...v0.0.10](https://github.example/owner/repo/compare/v0.0.9...v0.0.10)",
  );
});

test("a released fragment stays excluded after a rename followed by a rewrite", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  fragment("20261128-0900-original.new.md", "An already released change.\n\nReports include headers.");
  commit("chore: previous release");
  git("tag", "v0.0.9");

  const revised = "20261129-0900-revised.new.md";
  git("mv", "changelog.d/20261128-0900-original.new.md", `changelog.d/${revised}`);
  commit("chore: rename the fragment");
  fragment(revised, "Rewrite the old summary.\n\nReports preserve headers.");
  const subject = "fix: preserve report headers";
  const sha = commit(subject);

  const markdown = notes();
  assert.ok(markdown.includes(String.raw`- fix\: preserve report headers (${sha})`));
  assert.doesNotMatch(markdown, /Rewrite the old summary/);
});

test("a new fragment survives a later deletion of a released fragment with identical text", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  const markdown = "Improve report output.\n\nReports include totals.";
  fragment("20261128-0900-original.new.md", markdown);
  commit("chore: previous release");
  git("tag", "v0.0.9");

  fragment("20261129-0900-new.new.md", markdown);
  commit("feat: improve report output");
  git("rm", "changelog.d/20261128-0900-original.new.md");
  commit("chore: delete the released fragment");

  assert.match(notes(), /^## ✨ New\n\n- <details><summary>Improve report output\.<\/summary>/);
});

test("a new fragment renamed within the range is sorted by its final filename", (t) => {
  const { git, commit, fragment, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");

  fragment("20261129-0900-original.new.md", "Rename this fragment.\n\nThe export includes a header.");
  fragment("20261129-1000-other.new.md", "Keep this fragment.\n\nThe export includes a total.");
  commit("feat: add both fragments");
  git("mv", "changelog.d/20261129-0900-original.new.md", "changelog.d/20261129-1100-final.new.md");
  commit("chore: rename the new fragment");

  assert.deepEqual(
    notes().split("\n").filter((line) => line.startsWith("- <details>")),
    [
      "- <details><summary>Keep this fragment.</summary><p></p>",
      "- <details><summary>Rename this fragment.</summary><p></p>",
    ],
  );
});

test("reachable release tags are sorted by numeric version", (t) => {
  const { git, commit, fragment, notes } = fixture(t, "v0.0.11");
  commit("chore: previous release");
  git("tag", "v0.0.10");
  commit("chore: add a lower version tag closer to HEAD");
  git("tag", "v0.0.9");
  fragment(exportFilename, exportFragment);
  commit("feat: export reports");

  assert.equal(
    notes().split("\n").at(-1),
    "**Full Changelog**: [v0.0.10...v0.0.11](https://github.example/owner/repo/compare/v0.0.10...v0.0.11)",
  );
});

test("an in-range draft counts when renamed to a fragment", (t) => {
  const { cwd, git, commit, notes } = fixture(t);
  commit("chore: previous release");
  git("tag", "v0.0.9");
  writeFileSync(join(cwd, "export-draft.txt"), exportFragment + "\n");
  mkdirSync(join(cwd, "changelog.d"));
  const sha = commit("feat: draft export notes");
  git("mv", "export-draft.txt", "changelog.d/20261130-0900-export.new.md");
  commit("chore: finalize the fragment filename");

  assert.ok(notes().startsWith(`## ✨ New\n\n- <details><summary>Add report export. (${sha})</summary>`));
});

test("a draft present at the previous tag stays excluded when renamed to a fragment", (t) => {
  const { cwd, git, commit, notes } = fixture(t);
  writeFileSync(join(cwd, "export-draft.txt"), "An existing draft.\n\nChoose CSV for reports.\n");
  mkdirSync(join(cwd, "changelog.d"));
  commit("chore: previous release");
  git("tag", "v0.0.9");
  git("mv", "export-draft.txt", "changelog.d/20261130-0900-export.new.md");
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
  fragment("20261130-0900-released.new.md", "An already released change.\n\nReports include headers.");
  commit("feat: add the first change");
  git("tag", "v0.0.10");
  fragment("20261130-1000-new.new.md", "A new change.\n\nDownload reports as CSV.");
  fragment("20261130-1030-discarded.new.md", "Discarded at merge.\n\nDownload reports as JSON.");
  commit("feat: add changes after the release");

  git("switch", "--quiet", "main");
  git("merge", "--quiet", "--no-ff", "--no-commit", "topic");
  git("rm", "-f", "changelog.d/20261130-1030-discarded.new.md");
  fragment("20261130-1100-merge.new.md", "Added by the merge itself.\n\nDownload reports as text.");
  commit("chore: merge topic");

  assert.equal(
    notes(),
    "## ✨ New\n\n- <details><summary>A new change.</summary><p></p>\n\n  Download reports as CSV.\n\n  </details>\n\n" +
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
  fragment("20261130-1000-import.new.md", "Document the bulk import.\n\nImport several files at once.");
  const sha = commit("feat: import files");

  assert.ok(
    notes().startsWith(`## ✨ New\n\n- <details><summary>Document the bulk import. (${sha})</summary>`),
  );
});
