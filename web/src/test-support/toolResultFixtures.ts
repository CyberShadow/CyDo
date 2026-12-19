import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";
import type { ToolResult } from "../types";

type ResultFixture = Omit<ToolResult, "toolUseId">;

// Command and result from tests/data/opencode/shell-exit.sse.ndjson:10 and :16.
// The driver joins the two text parts with a newline.
export const opencodeShellExit = {
  command: "echo partial; exit 3",
  content: "partial\n\nExit code: 3",
  toolResult: { status: "completed", truncated: false, exit: 3 },
};

// session.tool.success for toolu_mock_00004 in tests/data/opencode/write-edit.sse.ndjson.
export const opencodeEditResult = {
  content: "Edited notes.txt (1 replacement)",
  toolResult: {
    files: [
      {
        file: "notes.txt",
        patch: [
          "Index: notes.txt",
          "===================================================================",
          "--- notes.txt",
          "+++ notes.txt",
          "@@ -1,1 +1,1 @@",
          "-hello world",
          "\\ No newline at end of file",
          "+hello opencode",
          "\\ No newline at end of file",
          "",
        ].join("\n"),
        status: "modified",
        additions: 1,
        deletions: 1,
      },
    ],
    truncated: false,
  },
} satisfies ResultFixture;

const cydoTaskResult = {
  content: JSON.stringify([
    { tid: 12, status: "completed", summary: "First task finished." },
    { description: "Second task", summary: "Second task finished." },
    "No further tasks",
  ]),
};

export const toolResultFixtures: Record<string, ResultFixture> = {
  "claude/Bash": {
    content: "Updated the file.",
    toolResult: {
      stdout: "Updated the file.",
      stderr: "One warning",
      bashEditDiff,
    },
  },
  "codex/commandExecution": {
    content: "Command output",
    toolResult: { exitCode: 0, durationMs: 125 },
  },
  "agy/run_command": {
    content: "Command output",
    toolResult: { exitCode: 0, durationMs: 125 },
  },
  "codex/exec_command": {
    content: "Wall time: 0.1 seconds\nOutput:\nCommand output",
  },
  "claude/Read": { content: "File content" },
  "claude/Edit": { content: "Could not edit the file", isError: true },
  "claude/WebSearch": {
    content: 'Links: [{"title":"Guide","url":"https://example.com/guide"}]',
  },
  "codex/webSearch": { content: "", toolResult: { query: "sample search" } },
  "codex/spawnAgent": {
    content: "",
    toolResult: {
      agentsStates: {
        child: { status: "completed", message: "Child finished." },
      },
    },
  },
  "claude/WebFetch": { content: "Fetched **Markdown**" },
  // tests/data/opencode/child-instructions.sse.ndjson, session.tool.success
  "opencode/read": {
    content:
      "Read file /workspace/instruction-fixture/data.txt, lines 1-1\n1: Contents of the child instruction fixture.",
  },
  "opencode/webfetch": { content: "[Next page](next)" },
  "opencode/websearch": {
    content: "1. [Search hit](https://example.com/hit)",
  },
  // tests/data/opencode/shell.sse.ndjson, session.tool.success
  "opencode/shell": {
    content: "hello-shell\n",
    toolResult: { status: "completed", truncated: false, exit: 0 },
  },
  "claude/Agent": { content: "The agent finished reviewing the files." },
  "claude/TaskOutput": {
    content: "",
    toolResult: { task: { status: "completed", output: "Task output" } },
  },
  "claude/TaskStop": { content: "", toolResult: { message: "Task stopped" } },
  "claude/TaskList": {
    content: "",
    toolResult: {
      tasks: [{ id: "1", status: "pending", subject: "Review changes" }],
    },
  },
  "claude/TaskGet": {
    content: "",
    toolResult: {
      task: {
        id: "1",
        subject: "Review changes",
        description: "Check the output.",
      },
    },
  },
  "cydo:Task": cydoTaskResult,
  "cydo:Ask": {
    content: JSON.stringify([
      { tid: 12, status: "answered", message: "Response from child." },
    ]),
  },
  "cydo:Answer": cydoTaskResult,
  "cydo:Request": cydoTaskResult,
};

// Commands and results from tests/data/opencode/shell-semantic.sse.ndjson.
export const opencodeShellSemantic = {
  toolResult: { status: "completed", truncated: false, exit: 0 },
  // Lines 9 and 16.
  emptyDiff: { command: "git diff", content: "(no output, exit code 0)" },
  // Lines 30 and 37.
  emptyRead: {
    command: "git show HEAD:empty.md",
    content: "(no output, exit code 0)",
  },
  // Lines 51 and 58.
  read: {
    command: "git show HEAD:example.md",
    content: "# Shell output\n\n3. Keep the marker\n",
  },
  // Lines 72 and 79.
  plan: { command: "cat a.d", content: "int value;\n" },
};
