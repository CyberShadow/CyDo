import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { h } from "preact";
import renderToString from "preact-render-to-string";
import {
  FileViewer,
  resolveFileContent,
} from "../../web/src/components/FileViewer";
import { ProbeView } from "../../web/src/headless/locator";
import { extractResultText } from "../../web/src/toolResultFields";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";

const backendLog = "/tmp/agy-default-policy.log";

// Antigravity only: the native run_command asks for ACP permission.
harnessTest(
  "runs an ordinary command under the default permission policy",
  {
    only: ["agy"],
    because: "Antigravity requests ACP permission for ordinary commands.",
    backendLogPath: backendLog,
  },
  async ({ client, agentType }) => {
    const command = "printf %s default-policy-ok";
    const tid = await client.createTask(agentType, `run command ${command}`);
    await client.waitForTurnIdle(tid, undefined, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    const task = client.tasks.get(tid)!;
    const tool = [...task.blocks.values()].find(
      (block) => block.type === "tool_use" && block.name === "run_command",
    );
    assert.ok(tool, "Expected a native run_command tool call");
    assert.ok(tool.result, "Expected the command to return a result");
    assert.equal(tool.result.isError ?? false, false);
    assert.equal(
      extractResultText(tool.result.content)?.trim(),
      "default-policy-ok",
    );

    const prefix = `[agy-${tid}] < `;
    const requests = readFileSync(backendLog, "utf8")
      .split("\n")
      .filter((line) => line.includes(prefix))
      .map((line) =>
        JSON.parse(line.slice(line.indexOf(prefix) + prefix.length)),
      )
      .filter((rpc) => rpc.method === "session/request_permission");
    assert.ok(
      requests.some(
        (rpc) => rpc.params.toolCall.rawInput.CommandLine === command,
      ),
      "Expected agy to request ACP permission for this command",
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "permission_prompt" &&
          frame.tid === tid,
      ),
      "The default policy should allow the command without prompting",
    );
  },
);

// Antigravity only: exercises native ACP file diffs and permission tool names.
harnessTest(
  "resolves native file changes under a tool name policy",
  {
    only: ["agy"],
    because: "Antigravity supplies file diffs and tool names in ACP messages.",
  },
  async ({ client, agentType, backend }) => {
    const written = join(backend.wsDir, "tracked-write.txt");
    const edited = join(backend.wsDir, "tracked-edit.txt");
    writeFileSync(edited, "header\nbefore\nfooter\n");
    writeTestConfig(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      `default_agent: agy
log_level: trace
workspaces:
  local:
    root: ${backend.wsDir}
    permissions:
      policy: '{{ "allow" if tool_name in ["write_file", "edit_file"] else "deny" }}'
`,
    );
    client.disconnect();
    await backend.restart();
    await client.reconnect();

    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    let turns = 0;
    async function checkChange(path: string, before: string, after: string) {
      turns++;
      await client.waitForTurnIdle(
        tid,
        undefined,
        (task) =>
          task.messages.filter((m) => m.type === "result").length === turns,
      );
      assert.equal(
        readFileSync(path, "utf8"),
        after,
        "native tool wrote the file",
      );
      const task = client.tasks.get(tid)!;
      const file = task.trackedFiles.get(path);
      assert.ok(file, `Expected a tracked file for ${path}`);
      assert.equal(file.edits.at(-1)?.status, "applied");
      const resolved = resolveFileContent(file, task.blocks, task.itemIdMap);
      assert.ok(resolved, `Expected FileViewer content for ${path}`);
      const latest = resolved.resolved.get(file.edits.length - 1);
      assert.ok(
        latest,
        `Expected FileViewer to resolve the last edit for ${path}`,
      );
      assert.deepEqual(
        latest.sourceBefore.fragments.map((f) => f.lines.join("\n")),
        [before],
      );
      assert.deepEqual(
        resolved.currentSource?.fragments.map((f) => f.lines.join("\n")),
        [after],
      );
    }

    await client.waitForTurnIdle(tid, undefined, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    turns++;

    client.sendMessage(tid, "create file tracked-write.txt with content first");
    await checkChange(written, "", "first");

    client.sendMessage(
      tid,
      "append to file tracked-write.txt with content second",
    );
    await checkChange(written, "first", "first\nsecond");

    client.sendMessage(
      tid,
      "edit file ./tracked-edit.txt replace before with AFTER",
    );
    await checkChange(
      edited,
      "header\nbefore\nfooter\n",
      "header\nAFTER\nfooter\n",
    );

    const task = client.tasks.get(tid)!;
    const edit = [...task.blocks.values()].find(
      (block) => block.type === "tool_use" && block.name === "edit_file",
    );
    assert.ok(edit, "Expected a native edit_file tool call");
    assert.equal(
      (edit.input as { Path: string }).Path,
      `${backend.wsDir}/./tracked-edit.txt`,
    );
    const diff = edit.result?.content;
    assert.ok(Array.isArray(diff), "Expected a native diff for the edit");
    assert.deepEqual(
      diff.map((entry) => [entry.type, entry.path]),
      [["diff", edited]],
    );
  },
);

// Antigravity only: exercises the native result of an edit without a diff.
harnessTest(
  "preserves a historical diff after a successful edit without a diff",
  {
    only: ["agy"],
    because:
      "Antigravity can report a successful file edit without an ACP diff.",
  },
  async ({ client, agentType, backend }) => {
    const path = join(backend.wsDir, "tracked-no-diff.txt");
    writeFileSync(path, "header\nbefore\nfooter\n");
    const tid = await client.createTask(
      agentType,
      "edit file tracked-no-diff.txt replace before with AFTER",
    );
    await client.waitForTurnIdle(tid, undefined, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    assert.equal(readFileSync(path, "utf8"), "header\nAFTER\nfooter\n");

    // agy omits the ACP diff for large files. Grow the file between turns so
    // CyDo has a small, known diff followed by a successful edit without one.
    const extraContent = "abcd\n".repeat(300_000);
    writeFileSync(path, "header\nAFTER\nfooter\n" + extraContent);
    client.sendMessage(
      tid,
      "edit file tracked-no-diff.txt replace AFTER with LATEST",
    );
    await client.waitForTurnIdle(
      tid,
      undefined,
      (task) =>
        task.messages.filter((message) => message.type === "result").length ===
        2,
    );

    assert.equal(
      readFileSync(path, "utf8"),
      "header\nLATEST\nfooter\n" + extraContent,
    );
    const task = client.tasks.get(tid)!;
    const file = task.trackedFiles.get(path);
    assert.ok(file, "Expected the edited file to be tracked");
    assert.deepEqual(
      file.edits.map((edit) => [edit.status, edit.payload!.mode]),
      [
        ["applied", "file_diff"],
        ["applied", "none"],
      ],
    );

    function viewer(selectedEditIndex: number | null) {
      return new ProbeView(client.waitFor.bind(client), () => {
        const task = client.tasks.get(tid)!;
        return renderToString(
          h(FileViewer, {
            linkedFiles: [],
            trackedFiles: task.trackedFiles,
            blocks: task.blocks,
            itemIdMap: task.itemIdMap,
            selectedFile: path,
            selectedEditIndex,
            viewMode: "diff",
            height: 300,
            onSelectFile() {},
            onSelectEdit() {},
            onChangeViewMode() {},
            onClose() {},
            onResize() {},
            onScrollToToolCall() {},
          }),
        );
      });
    }

    for (const selection of [null, 1]) {
      const view = viewer(selection);
      assert.equal(
        await view.locator(".content-viewer-tabs button").count(),
        0,
      );
      assert.equal(
        (await view.locator(".content-viewer-body").textContent())?.trim(),
        "Source is unavailable for this selection.",
      );
    }

    const historical = viewer(0);
    const tabs = historical.locator(".content-viewer-tabs");
    for (const label of ["Source", "Diff", "Cumulative"]) {
      assert.equal(await tabs.getByText(label, { exact: true }).count(), 1);
    }
    const diff = historical.locator(".content-viewer-body");
    assert.equal(await diff.getByText("before", { exact: true }).count(), 1);
    assert.equal(await diff.getByText("AFTER", { exact: true }).count(), 1);

    // Return the file to a size where agy reports the next edit's diff.
    writeFileSync(path, "header\nLATEST\nfooter\n");
    client.sendMessage(
      tid,
      "edit file tracked-no-diff.txt replace LATEST with FINAL",
    );
    await client.waitForTurnIdle(
      tid,
      undefined,
      (task) =>
        task.messages.filter((message) => message.type === "result").length ===
        3,
    );
    assert.equal(readFileSync(path, "utf8"), "header\nFINAL\nfooter\n");

    const latest = viewer(2);
    const latestTabs = latest.locator(".content-viewer-tabs");
    assert.equal(
      await latestTabs.getByText("Diff", { exact: true }).count(),
      1,
    );
    assert.equal(
      await latestTabs.getByText("Cumulative", { exact: true }).count(),
      0,
    );
    assert.equal(
      await viewer(1).locator(".content-viewer-tabs button").count(),
      0,
    );
  },
);
