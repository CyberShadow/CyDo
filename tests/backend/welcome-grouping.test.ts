import assert from "node:assert/strict";
import { mkdtempSync, realpathSync, rmdirSync } from "node:fs";
import { join } from "node:path";
import { BROWSE_ONLY_REASON } from "../../web/src/browseOnly";
import { expect } from "../../web/src/headless/locator";
import { taskView, welcomeView } from "../../web/src/headless/render";
import { parseRoute } from "../../web/src/routing";
import { harnessTest } from "../lib/harness";
import { writeTestConfig } from "../lib/config";

harnessTest(
  "Welcome labels projects outside configured roots",
  {},
  async ({ client, agentType, backend }) => {
    const directory = mkdtempSync(join(backend.wsDir, "welcome-project #"));
    try {
      const projectPath = realpathSync(directory);
      const title = "Pinned project task";
      const tid = await client.createDraftTask(
        agentType,
        title,
        "local",
        projectPath,
      );
      const task = await client.waitFor(title, () => {
        const task = client.tasks.get(tid);
        return task?.title === title ? task : undefined;
      });
      assert.equal(task.workspace, "local");
      assert.equal(task.projectPath, projectPath);
      await assert.rejects(
        client.createDraftTask(agentType, "Pathless task", "", ""),
        /Tasks cannot be started for projects outside their configured workspace/,
      );

      const pathlessTid = await client.createDraftTask(
        agentType,
        "Pathless task",
        "local",
        "",
      );
      const stoppedTid = await client["submitTask"]({
        workspace: "local",
        project_path: projectPath,
        agent_name: agentType,
      });
      client.sendMessage(stoppedTid, 'Please reply with "OK"');
      await client.waitFor("first turn finished", () =>
        client.tasks
          .get(stoppedTid)
          ?.messages.some((message) => message.type === "result"),
      );
      client.closeStdin(stoppedTid);
      await client.waitFor(
        "session stopped",
        () => client.tasks.get(stoppedTid)?.alive === false,
      );
      for (const id of [tid, pathlessTid, stoppedTid])
        assert.equal(client.tasks.get(id)?.browseOnly, false);

      const cursor = client.frames.length;
      writeTestConfig(
        "/tmp/playwright-home/.config/cydo/config.yaml",
        `
default_agent: ${agentType}
workspaces:
  local:
    root: ${JSON.stringify(backend.workDir)}
`,
      );
      const workspaces = await client.waitFor(
        "virtual project discovery",
        () => {
          for (const frame of client.frames.slice(cursor)) {
            if (
              "type" in frame &&
              frame.type === "workspaces_list" &&
              frame.workspaces.some(
                (workspace) =>
                  workspace.name === "" &&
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

      await assert.rejects(
        client.createDraftTask(
          agentType,
          "Outside project draft",
          "",
          projectPath,
        ),
        /Tasks cannot be started for projects outside their configured workspace/,
      );

      await client.waitFor(
        "both pinned tasks are browse-only",
        () =>
          client.tasks.get(tid)?.browseOnly &&
          client.tasks.get(stoppedTid)?.browseOnly,
      );
      assert.equal(client.tasks.get(pathlessTid)?.browseOnly, false);

      const welcome = welcomeView(client);
      const orphan = welcome.locator(".workspace-group", {
        hasText: "Other locations",
      });
      await expect(orphan.locator(".workspace-group-title")).toHaveText(
        "Other locations",
      );
      await expect(
        orphan.locator("span.sidebar-new-btn[aria-disabled=true]"),
      ).toHaveAttribute("title", BROWSE_ONLY_REASON);
      const projectLink = orphan.locator(".project-card .project-card-title");
      await expect(projectLink).toHaveText(projectPath);
      const href = await projectLink.getAttribute("href");
      assert.ok(href);
      const route = parseRoute(new URL(href, "https://cydo.example").pathname);
      assert.deepEqual(route, {
        workspace: "",
        project: projectPath,
        tid: null,
      });
      assert.equal(
        workspaces
          .find(({ name }) => name === route.workspace)
          ?.projects.find(({ name }) => name === route.project)?.path,
        projectPath,
      );
      const ungrouped = welcome.locator(".workspace-group", {
        hasText: title,
      });
      await expect(ungrouped.locator(".workspace-group-title")).toHaveText(
        "Ungrouped",
      );
      const legacy = ungrouped.locator(".project-card");
      await expect(legacy.locator(".project-card-title")).toHaveText(
        "Legacy tasks",
      );
      await expect(
        welcome.locator(".sidebar-label", { hasText: title }),
      ).toHaveCount(1);
      await expect(
        legacy.locator(".sidebar-label", { hasText: title }),
      ).toHaveCount(1);
      await expect(
        welcome.locator(".sidebar-label", { hasText: "Pathless task" }),
      ).toHaveCount(1);
      await expect(
        legacy.locator(".sidebar-label", { hasText: "Pathless task" }),
      ).toHaveCount(1);
      const stopped = client.tasks.get(stoppedTid)!;
      const stoppedLink = legacy.locator(".sidebar-item", {
        hasText: stopped.title || `Task ${stoppedTid}`,
      });
      const stoppedHref = await stoppedLink.getAttribute("href");
      assert.ok(stoppedHref);
      assert.deepEqual(
        parseRoute(new URL(stoppedHref, "https://cydo.example").pathname),
        {
          workspace: null,
          project: null,
          tid: String(stoppedTid),
        },
      );

      const pane = await taskView(client, stoppedTid);
      await expect(pane.locator(".resume-bar")).toContainText(
        BROWSE_ONLY_REASON,
      );
      await expect(pane.locator(".input-textarea")).toHaveCount(0);
      await expect(pane.locator(".btn-banner-resume")).toBeDisabled();

      const before = client.tasks.get(stoppedTid)!;
      const applyControl = client["control"].bind(client);
      const offset = client.frames.length;
      const refusal =
        "Tasks cannot be started for projects outside their configured workspace";
      client["control"] = (frame) => {
        if (
          frame.type === "error" &&
          frame.tid === stoppedTid &&
          frame.message.includes(refusal)
        )
          return;
        applyControl(frame);
      };
      try {
        client.resumeTask(stoppedTid);
        await client.waitFor("resume refused", () =>
          client.frames
            .slice(offset)
            .some(
              (frame) =>
                "type" in frame &&
                frame.type === "error" &&
                frame.tid === stoppedTid &&
                frame.message.includes(refusal),
            ),
        );
      } finally {
        client["control"] = applyControl;
      }
      const after = client.tasks.get(stoppedTid)!;
      assert.equal(after.status, before.status);
      assert.equal(after.alive, false);
    } finally {
      rmdirSync(directory);
    }
  },
);
