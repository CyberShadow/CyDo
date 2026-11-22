/**
 * Tests for the sandboxed project discovery feature (cydo discover).
 *
 * Tests 2-4 spin up their own per-test backend instances so each test can
 * exercise a specific workspace/sandbox configuration without interfering
 * with the shared per-worker backend from the main fixture.
 *
 * All four tests are agent-type-agnostic and run only under the "claude"
 * project to avoid redundant execution.
 */
import { test, expect } from "../playwright-fixtures";
import { spawnSync } from "child_process";
import {
  accessSync,
  constants,
  existsSync,
  mkdirSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
} from "fs";
import { writeTestConfig } from "./test-config";

import {
  BACKEND_URL,
  waitForBackend,
  spawnBackend,
  killBackend,
  createWorkDir,
  initGitRepo,
} from "./discover-helpers";

// ---------------------------------------------------------------------------
// Test 1: cydo discover works as a standalone subcommand
// ---------------------------------------------------------------------------

test("cydo discover subcommand works standalone", { tag: "@claude-only" }, ({}, testInfo) => {

  const result = spawnSync(
    process.env.CYDO_BIN!,
    ["discover", "/tmp/cydo-test-workspace", "local", "", ""],
    { encoding: "utf8" },
  );

  expect(result.status).toBe(0);

  const projects = JSON.parse(result.stdout) as Array<{
    path: string;
    name: string;
  }>;

  // /tmp/cydo-test-workspace is itself a git repo → single project returned
  // with name = basename(root) and path = root.
  expect(projects).toHaveLength(1);
  expect(projects[0]).toMatchObject({
    path: "/tmp/cydo-test-workspace",
    name: "cydo-test-workspace",
  });
});

// ---------------------------------------------------------------------------
// Test 2: sandboxed discovery with empty_dir masking excludes masked project
// ---------------------------------------------------------------------------

test(
  "sandboxed discovery with empty_dir masking excludes masked project",
  { tag: "@claude-only" },
  async ({ page }, testInfo) => {

    // This test requires real bwrap.  In the Nix test environment the
    // fake-bwrap wrapper strips all bind-mount flags, so empty_dir overlays
    // have no effect and the masked project would still be found.
    const hasRealBwrap =
      existsSync("/run/wrappers/bin/bwrap") ||
      existsSync("/usr/bin/bwrap");
    test.skip(
      !hasRealBwrap,
      "real bwrap not found; empty_dir masking requires real bwrap",
    );

    const { workDir, workerHome } = createWorkDir("bwrap");
    const wsRoot = "/tmp/cydo-discover-bwrap";
    rmSync(wsRoot, { recursive: true, force: true });

    initGitRepo(`${wsRoot}/project-alpha`);
    initGitRepo(`${wsRoot}/project-beta`);

    // project-beta is masked with an empty_dir overlay in the sandbox config
    // so the discovery process cannot see its .git directory.
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      [
        "workspaces:",
        "  myws:",
        `    root: ${wsRoot}`,
        "    sandbox:",
        "      paths:",
        `        ${wsRoot}/project-beta: empty_dir`,
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      // project-alpha should appear (not masked)
      await expect(
        page.locator(".project-card-title", { hasText: "project-alpha" }),
      ).toBeVisible();

      // project-beta must NOT appear (masked by empty_dir overlay)
      await expect(
        page.locator(".project-card-title", { hasText: "project-beta" }),
      ).not.toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Real Bubblewrap tmpfs directory-parent child carve-out
// ---------------------------------------------------------------------------

test(
  "real Bubblewrap tmpfs directory parent exposes a child bind, not empty_dir/empty_file descendants",
  { tag: "@claude-only" },
  () => {
    const bwrapCandidates = ["/run/wrappers/bin/bwrap", "/usr/bin/bwrap"];
    const bwrapPath = bwrapCandidates.find(
      (path) => {
        try {
          accessSync(path, constants.X_OK);
          return true;
        } catch {
          return false;
        }
      },
    );
    if (bwrapPath === undefined) {
      if (!bwrapCandidates.some(existsSync)) {
        test.skip(
          true,
          "real Bubblewrap is absent from /run/wrappers/bin/bwrap and /usr/bin/bwrap",
        );
        return;
      }
      throw new Error(
        `fixed Bubblewrap path exists but is not executable: ${bwrapCandidates.filter(existsSync).join(", ")}`,
      );
    }

    // This covers only a tmpfs directory parent: empty_dir cannot create a
    // missing descendant mountpoint, and empty_file is necessarily a leaf.
    const fixtureRoot = mkdtempSync("/tmp/cydo-bwrap-tmpfs-");
    try {
      const fixtureName = fixtureRoot.split("/").at(-1)!;
      const hostParent = `${fixtureRoot}/host-parent`;
      const hostChild = `${fixtureRoot}/host-child`;
      const parentMarker = `host-parent-marker-${fixtureName}`;
      const parentValue = `host-parent-value-${fixtureName}`;
      const childMarker = `host-child-marker-${fixtureName}`;
      const childValue = `host-child-value-${fixtureName}`;
      const childDestination = `${hostParent}/child`;

      mkdirSync(hostParent);
      mkdirSync(hostChild);
      writeFileSync(`${hostParent}/${parentMarker}`, `${parentValue}\n`);
      writeFileSync(`${hostChild}/${childMarker}`, `${childValue}\n`);

      const probe = [
        `if [ -e "${hostParent}/${parentMarker}" ]; then`,
        "  printf 'host-parent-marker=visible\\n'",
        "else",
        "  printf 'host-parent-marker=absent\\n'",
        "fi",
        `if [ -f "${childDestination}/${childMarker}" ]; then`,
        `  IFS= read -r child_value < "${childDestination}/${childMarker}"`,
        "  printf 'host-child-marker=%s\\n' \"$child_value\"",
        "else",
        "  printf 'host-child-marker=missing\\n'",
        "fi",
      ].join("\n");
      const result = spawnSync(
        bwrapPath,
        [
          "--ro-bind",
          "/",
          "/",
          "--tmpfs",
          hostParent,
          "--ro-bind",
          hostChild,
          childDestination,
          "/bin/sh",
          "-c",
          probe,
        ],
        { encoding: "utf8" },
      );
      const diagnostics = [
        `bwrap: ${bwrapPath}`,
        `status: ${result.status}`,
        `stdout:\n${result.stdout}`,
        `stderr:\n${result.stderr}`,
      ].join("\n");

      expect(result.status, diagnostics).toBe(0);
      expect(result.stdout, diagnostics).toBe(
        `host-parent-marker=absent\nhost-child-marker=${childValue}\n`,
      );
    } finally {
      rmSync(fixtureRoot, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test 5: custom is_project expression (has_entry: .git OR has_file: CLAUDE.md)
// ---------------------------------------------------------------------------

test(
  "custom is_project expression discovers directories matching either criterion",
  { tag: "@claude-only" },
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("expr");
    const wsRoot = "/tmp/cydo-discover-expr";
    rmSync(wsRoot, { recursive: true, force: true });

    // project-git: has .git directory (via git init)
    initGitRepo(`${wsRoot}/project-git`);

    // project-claude: has only CLAUDE.md (not a git repo)
    mkdirSync(`${wsRoot}/project-claude`, { recursive: true });
    writeFileSync(`${wsRoot}/project-claude/CLAUDE.md`, "# Project\n");

    // project-both: has both .git and CLAUDE.md
    initGitRepo(`${wsRoot}/project-both`);
    writeFileSync(`${wsRoot}/project-both/CLAUDE.md`, "# Project\n");

    // plain-dir: empty directory — should NOT be discovered
    mkdirSync(`${wsRoot}/plain-dir`, { recursive: true });

    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      [
        "workspaces:",
        "  testws:",
        `    root: ${wsRoot}`,
        "    project_discovery:",
        "      is_project: \"{{ has_entry('.git') or has_file('CLAUDE.md') }}\"",
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      await expect(
        page.locator(".project-card-title", { hasText: "project-git" }),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title", { hasText: "project-claude" }),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title", { hasText: "project-both" }),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title", { hasText: "plain-dir" }),
      ).not.toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test 6: custom recurse_when discovers nested projects
// ---------------------------------------------------------------------------

test(
  "recurse_when: true discovers nested git repos inside a project",
  { tag: "@claude-only" },
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("nested");
    const wsRoot = "/tmp/cydo-discover-nested";
    rmSync(wsRoot, { recursive: true, force: true });

    // mono/.git and mono/sub/.git — nested repos
    initGitRepo(`${wsRoot}/mono`);
    initGitRepo(`${wsRoot}/mono/sub`);

    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      [
        "workspaces:",
        "  mono:",
        `    root: ${wsRoot}`,
        "    project_discovery:",
        "      is_project: \"{{ has_entry('.git') }}\"",
        "      recurse_when: \"{{ true }}\"",
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      // Both the outer and inner repos must appear
      await expect(
        page.locator(".project-card-title[title='mono']"),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title[title='mono/sub']"),
      ).toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test 7: hard-coded project list using equals: [{{relative_path}}, ...]
// ---------------------------------------------------------------------------

test(
  "hard-coded project list with equals discovers only named directories",
  { tag: "@claude-only" },
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("list");
    const wsRoot = "/tmp/cydo-discover-list";
    rmSync(wsRoot, { recursive: true, force: true });

    // Three plain directories — none have .git
    mkdirSync(`${wsRoot}/alpha`, { recursive: true });
    mkdirSync(`${wsRoot}/beta`, { recursive: true });
    mkdirSync(`${wsRoot}/gamma`, { recursive: true });

    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      [
        "workspaces:",
        "  work:",
        `    root: ${wsRoot}`,
        "    project_discovery:",
        "      is_project: \"{{ relative_path == 'alpha' or relative_path == 'gamma' }}\"",
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      await expect(
        page.locator(".project-card-title", { hasText: "alpha" }),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title", { hasText: "gamma" }),
      ).toBeVisible();
      await expect(
        page.locator(".project-card-title", { hasText: "beta" }),
      ).not.toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test 8: depth control via less_than expression
// ---------------------------------------------------------------------------

test(
  "depth-limited recurse_when stops recursion at the configured depth",
  { tag: "@claude-only" },
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("depth");
    const wsRoot = "/tmp/cydo-discover-depth";
    rmSync(wsRoot, { recursive: true, force: true });

    // a/b/c/d — d has .git but is at depth 3 (a=1, b=2, c=3, d=4 inside c)
    initGitRepo(`${wsRoot}/a/b/c/d`);

    const configPath = `${workerHome}/.config/cydo/config.yaml`;

    // With depth limit 2: d is NOT reachable (scanning stops at depth 2)
    writeTestConfig(
      configPath,
      [
        "workspaces:",
        "  deep:",
        `    root: ${wsRoot}`,
        "    project_discovery:",
        "      is_project: \"{{ has_entry('.git') }}\"",
        "      recurse_when: \"{{ depth < 2 }}\"",
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      // d is too deep — must not appear
      await expect(
        page.locator(".project-card-title", { hasText: "d" }),
      ).not.toBeVisible();

      // Increase depth limit to 4: d IS reachable now
      writeTestConfig(
        configPath,
        [
          "workspaces:",
          "  deep:",
          `    root: ${wsRoot}`,
          "    project_discovery:",
          "      is_project: \"{{ has_entry('.git') }}\"",
          "      recurse_when: \"{{ depth < 4 }}\"",
        ].join("\n") + "\n",
      );

      await expect(
        page.locator(".project-card-title", { hasText: "d" }),
      ).toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot, { recursive: true, force: true });
    }
  },
);
