import { test } from "../playwright-fixtures";
import { expect } from "./fixtures";
import { rmSync } from "fs";
import { writeTestConfig } from "../harness-ui/test-config";
import {
  BACKEND_URL,
  waitForBackend,
  spawnBackend,
  killBackend,
  createWorkDir,
  initGitRepo,
} from "../harness-ui/discover-helpers";

// ---------------------------------------------------------------------------
// Test 3: config reload triggers re-discovery and updates the welcome page
// ---------------------------------------------------------------------------

test(
  "config reload triggers re-discovery with new workspace",
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("reload");

    // Second workspace: a directory containing one git repo.
    const wsRoot2 = "/tmp/cydo-discover-reload";
    rmSync(wsRoot2, { recursive: true, force: true });
    initGitRepo(`${wsRoot2}/new-project`);

    // Initial config: only the existing test workspace.
    const configPath = `${workerHome}/.config/cydo/config.yaml`;
    writeTestConfig(
      configPath,
      ["workspaces:", "  ws1:", "    root: /tmp/cydo-test-workspace"].join(
        "\n",
      ) + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      // Initial workspace project is visible.
      await expect(
        page.locator(".project-card-title", {
          hasText: "cydo-test-workspace",
        }),
      ).toBeVisible();

      // Update config to add a second workspace.
      // The backend watches config.yaml via inotify (closeWrite event) and
      // calls discoverAllWorkspaces() + broadcasts workspaces_list on change.
      writeTestConfig(
        configPath,
        [
          "workspaces:",
          "  ws1:",
          "    root: /tmp/cydo-test-workspace",
          "  ws2:",
          `    root: ${wsRoot2}`,
        ].join("\n") + "\n",
      );

      // The new workspace's project appears after the reload-triggered broadcast.
      await expect(
        page.locator(".project-card-title", { hasText: "new-project" }),
      ).toBeVisible();

      // Original workspace still present.
      await expect(
        page.locator(".project-card-title", {
          hasText: "cydo-test-workspace",
        }),
      ).toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
      rmSync(wsRoot2, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test 4: discovery failure for non-existent workspace root is handled
// ---------------------------------------------------------------------------

test(
  "discovery failure for non-existent workspace root is handled gracefully",
  async ({ page }, testInfo) => {

    const { workDir, workerHome } = createWorkDir("fail");

    // "badws" points at a path that does not exist.
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      [
        "workspaces:",
        "  goodws:",
        "    root: /tmp/cydo-test-workspace",
        "  badws:",
        "    root: /tmp/this-path-does-not-exist-for-discover-test",
      ].join("\n") + "\n",
    );

    const proc = spawnBackend(workDir, workerHome);
    try {
      // The backend must start successfully — discovery failure must not crash it.
      await waitForBackend(proc);
      await page.goto(BACKEND_URL + "/");

      // Page loads: the backend is alive after the failed discovery.
      await expect(
        page.locator(".welcome-page-header .logo-banner"),
      ).toBeVisible();

      // The good workspace still shows its project.
      await expect(
        page.locator(".project-card-title", {
          hasText: "cydo-test-workspace",
        }),
      ).toBeVisible();

      // The failing workspace is NOT rendered: zero projects → no workspace
      // group element in the DOM (WelcomePage returns null when projects=[]).
      await expect(
        page.locator(".workspace-group-title", { hasText: "badws" }),
      ).not.toBeVisible();
    } finally {
      await killBackend(proc);
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);
