import { decodeStreamingAskQuestions } from "../askUserQuestion";
import {
  ToolCallLabel,
  toolInputView,
  toolResultView,
} from "../components/ToolCall";
import { ContextDisclosure } from "../components/ContextDisclosure";
import { CopyButton } from "../components/CopyButton";
import { blockToolCall } from "../toolInput";
import type { AgentContextEvent } from "../protocol";
import type { Block } from "../types";
import { toolInputFixtures } from "./toolInputFixtures";
import { toolResultFixtures } from "./toolResultFixtures";

export const toolContextRecord = {
  type: "agent/context",
  uuid: "tool-context",
  category: "hook_additional_context",
  kind: "model_context",
  model_text: ["Context supplied by a hook"],
  owner: { kind: "tool", id: "Bash" },
} satisfies AgentContextEvent;

export const onViewFile = () => {};

export const inputBlocks = Object.fromEntries(
  Object.entries(toolInputFixtures).map(([key, fixture]) => [
    key,
    {
      type: "tool_use",
      itemId: key,
      creationOrder: 1,
      completed: true,
      text: "",
      name: fixture.name,
      driver: fixture.driver,
      toolServer: fixture.toolServer,
      input: fixture.sample,
      ask:
        fixture.ctx?.ask ??
        (fixture.name === "AskUserQuestion"
          ? { questions: decodeStreamingAskQuestions(fixture.sample.questions) }
          : undefined),
      result: fixture.ctx?.result,
    } satisfies Block,
  ]),
);

const diffOutput =
  "diff --git a/file.txt b/file.txt\n--- a/file.txt\n+++ b/file.txt\n@@ -1 +1 @@\n-old\n+new";

const genericBlock = {
  ...inputBlocks["claude/Bash"]!,
  name: "Generic",
  input: {},
};
export const resultBlocks: Record<string, Block> = {
  ...Object.fromEntries(
    Object.entries(toolResultFixtures).map(([key, fixture]) => [
      key,
      { ...inputBlocks[key]!, result: { toolUseId: key, ...fixture } },
    ]),
  ),
  "OpenCode raw fetch": {
    ...inputBlocks["opencode/webfetch"]!,
    input: { ...inputBlocks["opencode/webfetch"]!.input, format: "text" },
    result: {
      toolUseId: "raw-fetch",
      ...toolResultFixtures["opencode/webfetch"]!,
    },
  },
  "OpenCode background shell": {
    ...inputBlocks["opencode/shell"]!,
    input: { ...inputBlocks["opencode/shell"]!.input, background: true },
    // Shape from tests/data/opencode/background-shell.sse.ndjson.
    result: {
      toolUseId: "background-shell",
      content:
        "Command moved to the background (shell ID: sh_fixture).\nPID: 350",
      toolResult: {
        status: "running",
        truncated: false,
        shellID: "sh_fixture",
        pid: 350,
      },
    },
  },
  "Claude Agent usage": {
    ...inputBlocks["claude/Agent"]!,
    result: {
      toolUseId: "agent-usage",
      content: "The agent finished.",
      toolResult: { totalDurationMs: 1200, totalToolUseCount: 2 },
    },
  },
  "semantic diff": {
    ...inputBlocks["claude/Bash"]!,
    input: { command: "git diff" },
    result: {
      toolUseId: "diff",
      content: diffOutput,
      toolResult: { stdout: diffOutput },
    },
  },
  "MCP text": {
    ...genericBlock,
    toolServer: "sample",
    result: { toolUseId: "mcp-text", content: "Search result text" },
  },
  "MCP structured": {
    ...genericBlock,
    driver: "codex",
    toolServer: "sample",
    result: {
      toolUseId: "mcp-structured",
      content: "",
      toolResult: { summary: "Search summary" },
    },
  },
  "plain text": {
    ...genericBlock,
    result: { toolUseId: "plain", content: "Result text" },
  },
  "standalone array": {
    ...genericBlock,
    result: {
      toolUseId: "array",
      content: "",
      toolResult: ["Additional output"],
    },
  },
  "unknown fields": {
    ...genericBlock,
    result: {
      toolUseId: "fields",
      content: "",
      toolResult: { trace: "Trace start\nTrace end" },
    },
  },
  "image and text": {
    ...genericBlock,
    result: {
      toolUseId: "image",
      content: [
        { type: "text", text: "One image" },
        { type: "image", media_type: "image/png", data: "aW1hZ2U=" },
      ],
    },
  },
};

export function* toolHeightFixtureTrees() {
  for (const [key, block] of Object.entries(inputBlocks)) {
    const call = blockToolCall(block);
    const view = toolInputView(
      call.name,
      call.toolServer,
      call.driver,
      call.input,
      call,
    );
    yield { key, body: view.body, subtitle: view.subtitle };
  }
  for (const [key, block] of Object.entries(resultBlocks)) {
    const view = toolResultView(blockToolCall(block), {
      semantic:
        key === "semantic diff"
          ? { kind: "output", command: "git diff", output: [{ kind: "diff" }] }
          : null,
      localFileAccess: null,
      onViewFile,
    });
    yield { key, body: view.body, hasResultContent: view.hasContent };
  }
  const rawPatch = {
    ...inputBlocks["codex/apply_patch"]!,
    input: { input: "Raw patch preview\n+first line\n+second line" },
  };
  const rawPatchCall = blockToolCall(rawPatch);
  yield {
    key: "apply_patch raw preview",
    body: toolInputView(
      rawPatchCall.name,
      rawPatchCall.toolServer,
      rawPatchCall.driver,
      rawPatchCall.input,
      rawPatchCall,
    ).body,
  };
  // Header and copy chrome sit outside the view bodies.
  yield {
    key: "header label",
    body: <ToolCallLabel name="Task" toolServer="cydo" />,
  };
  yield {
    key: "context footer",
    body: <ContextDisclosure records={[toolContextRecord]} variant="footer" />,
  };
  yield { key: "copy chrome", body: <CopyButton text="Copy me" /> };
}
