import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmdirSync } from "node:fs";
import { expect } from "../../web/src/headless/locator";
import { welcomeView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

harnessTest(
  "Welcome labels projects outside configured roots",
  {},
  async ({ client, agentType }) => {
    const directory = mkdtempSync("/tmp/cydo-welcome-project-");
    try {
      const projectPath = realpathSync(directory);
      const drafts = [
        ["Orphan project task", "", projectPath],
        ["Pathless task", "", ""],
        ["Pinned project task", "local", projectPath],
      ] as const;
      for (const [title, workspace, path] of drafts) {
        const tid = await client.createDraftTask(
          agentType,
          title,
          workspace,
          path,
        );
        const task = await client.waitFor(title, () => {
          const task = client.tasks.get(tid);
          return task?.title === title ? task : undefined;
        });
        assert.equal(task.workspace ?? "", workspace);
        assert.equal(task.projectPath ?? "", path);
      }

      const cursor = client.frames.length;
      client.refreshWorkspaces();
      const workspaces = await client.waitFor(
        "virtual project discovery",
        () => {
          for (const frame of client.frames.slice(cursor)) {
            if (
              "type" in frame &&
              frame.type === "workspaces_list" &&
              frame.workspaces.some((workspace) =>
                workspace.projects.some(
                  (project) => project.path === projectPath,
                ),
              )
            ) {
              return frame.workspaces;
            }
          }
          return undefined;
        },
      );
      const blank = workspaces.find((workspace) => workspace.name === "");
      assert.ok(blank);
      const project = blank.projects.find(({ path }) => path === projectPath);
      assert.equal(project?.name, projectPath);
      const local = workspaces.find((workspace) => workspace.name === "local");
      assert.ok(local);
      assert.equal(
        local.projects.some(({ path }) => path === projectPath),
        false,
      );

      const welcome = welcomeView(client);
      const orphan = welcome.locator(".workspace-group", {
        hasText: "Orphan project task",
      });
      await expect(orphan.locator(".workspace-group-title")).toHaveText(
        "Other locations",
      );
      await expect(
        orphan.locator(".project-card .project-card-title"),
      ).toHaveText(projectPath);
      const ungrouped = welcome.locator(".workspace-group", {
        hasText: "Pathless task",
      });
      await expect(ungrouped.locator(".workspace-group-title")).toHaveText(
        "Ungrouped",
      );
      const legacy = ungrouped.locator(".project-card");
      await expect(legacy.locator(".project-card-title")).toHaveText(
        "Legacy tasks",
      );
      for (const title of ["Pathless task", "Pinned project task"]) {
        await expect(
          welcome.locator(".sidebar-label", { hasText: title }),
        ).toHaveCount(1);
        await expect(
          legacy.locator(".sidebar-label", { hasText: title }),
        ).toHaveCount(1);
      }
    } finally {
      rmdirSync(directory);
    }
  },
);
