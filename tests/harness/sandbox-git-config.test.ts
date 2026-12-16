import assert from "node:assert/strict";
import { harnessTest } from "../lib/harness";

harnessTest(
  "agent shell sees the sandbox Git config overlay",
  {},
  async ({ client, agentType }) => {
    const command = "git config --show-origin --get commit.gpgsign | base64";
    const tid = await client.createTask(
      agentType,
      `Please run command ${command}`,
    );
    await client.waitFor("turn/result", () =>
      client.tasks
        .get(tid)
        ?.messages.some((message) => message.type === "result"),
    );
    const name = {
      claude: "Bash",
      codex: "commandExecution",
      copilot: "Bash",
      pi: "bash",
      agy: "run_command",
      opencode: "shell",
    }[agentType];
    const tool =
      agentType === "pi"
        ? client.toolBlocks(tid, "pi/bash")[0]
        : [...client.tasks.get(tid)!.blocks.values()].find(
            (block) => block.type === "tool_use" && block.name === name,
          );
    assert.ok(tool, `Missing ${name} tool use`);
    assert.ok(JSON.stringify(tool.input).includes(command));

    const content = tool.result?.content;
    const output = [
      tool.output,
      ...(typeof content === "string"
        ? [content]
        : (content ?? []).map((part) => part.text)),
    ];
    // Base64 encodes "file:/" as "ZmlsZTov" and may wrap the origin onto two lines.
    const decoded = output.flatMap((text) =>
      Array.from(
        (text ?? "").matchAll(
          /^ZmlsZTov[A-Za-z0-9+/=]*(?:\r?\n[A-Za-z0-9+/=]+)*/gm,
        ),
        ([encoded]) => Buffer.from(encoded, "base64").toString("utf8"),
      ),
    );
    assert.ok(
      decoded.some((line) =>
        /^file:\/tmp\/cydo-backend\/runtime\/cydo\/[^/\t\n]+\tfalse\n$/.test(
          line,
        ),
      ),
      `Expected signing disabled by the runtime Git config, got ${JSON.stringify(
        output,
      )}`,
    );
  },
);
