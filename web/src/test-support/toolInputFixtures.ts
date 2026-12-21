import type { toolInputView } from "../components/ToolCall";
import { formatDuration } from "../time";

export interface ToolInputFixture {
  name: string;
  driver?: string;
  toolServer?: string;
  sample: Record<string, unknown>;
  nested?: string[];
  remainder?: string[];
  specializedLabels?: string[];
  emptyDefaults?: string[];
  derived?: Record<string, (value: unknown) => DerivedRendering | undefined>;
  ctx?: Parameters<typeof toolInputView>[4];
}

interface DerivedRendering {
  selector?: string;
  text?: string;
  absent?: string;
}

const tag = (text: string): DerivedRendering => ({
  selector: ".tool-subtitle-tag",
  text,
});

const matchingTag = (accepted: unknown, label: string) => (value: unknown) =>
  value === accepted ? tag(label) : undefined;

const hiddenText = (value: unknown): DerivedRendering | undefined =>
  typeof value === "string" && value.trim() !== "" ? {} : undefined;

const booleanTag = (label: string) => (value: unknown) =>
  value === true ? tag(label) : value === false ? {} : undefined;

const preview = (value: unknown): DerivedRendering | undefined =>
  typeof value === "string"
    ? { selector: "pre.write-content", text: value }
    : undefined;

const nonEmptyPreview = (value: unknown) =>
  typeof value === "string" && value.trim() !== "" ? preview(value) : undefined;

const editSide =
  (selector: string, prefix: string) =>
  (value: unknown): DerivedRendering | undefined =>
    typeof value === "string"
      ? value === ""
        ? { selector: ".diff-view", absent: selector }
        : { selector, text: prefix + value }
      : undefined;

const timeout = (value: unknown): DerivedRendering | undefined =>
  typeof value === "number"
    ? tag(value >= 1000 ? `${value / 1000}s` : `${value}ms`)
    : undefined;

const range = (offset: number, limit: number): DerivedRendering => ({
  selector: ".tool-subtitle",
  text: `(${offset}–${offset + limit - 1})`,
});

const samplePatch =
  "*** Begin Patch\n*** Add File: sample.txt\n+sample patch content\n*** End Patch";

export const applyPatchCompetingAliases = {
  input: "--- /first.txt\n+++ /first.txt\n@@ -1,2 +1,2 @@\n-old\n+new",
  patchText:
    "*** Begin Patch\n*** Add File: /second.txt\n+second\n*** End Patch",
};

// OpenCode patch input uses a context-only hunk header.
export const opencodeRenamePatch = {
  source: "docs/before.txt",
  destination: "docs/after.txt",
  input: {
    patchText: [
      "*** Begin Patch",
      "*** Update File: docs/before.txt",
      "*** Move to: docs/after.txt",
      "@@",
      "-old line",
      "+new line",
      "*** End Patch",
    ].join("\n"),
  },
};

const opencodeAddSection = "*** Add File: new.txt\n+new file";
const opencodeMoveSection =
  "*** Update File: before.txt\n*** Move to: after.txt\n@@\n unchanged";

export const opencodeMultiFilePatch = {
  add: opencodeAddSection,
  move: opencodeMoveSection,
  patchText: `*** Begin Patch\n${opencodeAddSection}\n${opencodeMoveSection}\n*** End Patch`,
};

const shellCommand = { command: "echo sample-command" };
const shell = {
  ...shellCommand,
  description: "Sample shell description",
};
const search = {
  pattern: "sample-pattern",
  glob: "*.sample",
  path: "/sample/search",
};
const task = {
  prompt: "Sample task prompt",
  description: "Sample task description",
  subagent_type: "sample-agent",
};
const questionText =
  (selector: string) =>
  (value: unknown): DerivedRendering | undefined =>
    typeof value === "string" ? { selector, text: value } : undefined;

const questionMarkdown =
  (selector: string, section: string) =>
  (value: unknown): DerivedRendering | undefined =>
    typeof value === "string"
      ? value.trim()
        ? { selector: `${selector} p`, text: value }
        : { selector: section, absent: `${selector} p` }
      : undefined;

const collaboration = {
  prompt: "Sample collaboration prompt",
  receiverThreadIds: [],
  model: "sample-model",
  reasoningEffort: "sample-effort",
};
const question = {
  sample: {
    questions: [
      {
        question: "Which sample option?",
        header: "Sample heading",
        multiSelect: true,
        options: [
          { label: "Sample option", description: "Sample option description" },
        ],
      },
    ],
  },
  nested: ["questions.0", "questions.0.options.0"],
  derived: {
    "questions.0.question": questionMarkdown(
      ".ask-question-text",
      ".ask-question",
    ),
    "questions.0.header": questionText(".ask-question-header"),
    "questions.0.options.0.label": questionText(".ask-option-label"),
    "questions.0.options.0.description": questionMarkdown(
      ".ask-option-desc",
      ".ask-option",
    ),
    "questions.0.multiSelect": (value: unknown) =>
      value === true
        ? { selector: ".ask-multi-hint", text: "Multiple selections allowed" }
        : undefined,
  },
};

export const toolInputFixtures: Record<string, ToolInputFixture> = {
  "codex/fileChange": {
    name: "fileChange",
    driver: "codex",
    sample: {
      changes: [
        {
          path: "/sample/change.txt",
          kind: { type: "update", move_path: null },
          diff: "sample file content",
        },
      ],
    },
    nested: ["changes.0", "changes.0.kind"],
    derived: {
      "changes.0.kind.type": matchingTag("update", "Patch"), // U3: operation label.
      // U4: Codex app-server v2 PatchChangeKind::Update has an optional move_path.
      "changes.0.kind.move_path": (value) =>
        value === null
          ? {
              selector: ".tool-subtitle-path",
              text: "/sample/change.txt",
              absent: ".filechange-list .field-label",
            }
          : undefined,
      "changes.0.diff": preview, // U1: the Codex preview accepts empty diff text.
    },
  },
  "codex/apply_patch": {
    name: "apply_patch",
    driver: "codex",
    sample: { input: samplePatch },
    derived: {
      input: (value) =>
        typeof value === "string" && value.trim() !== ""
          ? preview(value === samplePatch ? "sample patch content\n" : value)
          : undefined,
    },
  },
  "codex/exec": {
    name: "exec",
    driver: "codex",
    sample: { input: 'console.log("sample script")' },
  },
  "codex/wait": {
    name: "wait",
    driver: "codex",
    sample: {
      cell_id: "sample-cell",
      yield_time_ms: 1500,
      max_tokens: 20,
      terminate: false,
    },
    derived: { yield_time_ms: timeout, terminate: booleanTag("terminate") },
  },
  "codex/subAgentActivity": {
    name: "subAgentActivity",
    driver: "codex",
    sample: {
      kind: "sample-kind",
      agentPath: "/sample/agent",
      agentThreadId: "sample-thread",
    },
    derived: { agentThreadId: hiddenText },
  },
  "codex/spawnAgent": {
    name: "spawnAgent",
    driver: "codex",
    sample: collaboration,
  },
  "codex/sendInput": {
    name: "sendInput",
    driver: "codex",
    sample: { prompt: "Sample follow-up prompt", receiverThreadIds: [] },
  },
  "codex/resumeAgent": {
    name: "resumeAgent",
    driver: "codex",
    sample: { receiverThreadIds: ["sample-receiver"] },
    derived: { "receiverThreadIds.0": hiddenText },
  },
  "codex/closeAgent": {
    name: "closeAgent",
    driver: "codex",
    sample: { receiverThreadIds: ["sample-receiver"] },
    derived: { "receiverThreadIds.0": hiddenText },
  },
  "codex/sendMessage": {
    name: "sendMessage",
    driver: "codex",
    sample: { prompt: "Sample message", receiverThreadIds: [] },
  },
  "codex/followupTask": {
    name: "followupTask",
    driver: "codex",
    sample: { prompt: "Sample follow-up prompt", receiverThreadIds: [] },
  },
  "codex/interruptAgent": {
    name: "interruptAgent",
    driver: "codex",
    sample: { receiverThreadIds: ["sample-receiver"] },
    derived: { "receiverThreadIds.0": hiddenText },
  },
  "codex/webSearch": {
    name: "webSearch",
    driver: "codex",
    sample: { query: "sample web query" },
  },
  "codex/commandExecution": {
    name: "commandExecution",
    driver: "codex",
    sample: shellCommand,
  },
  "codex/local_shell_call": {
    name: "local_shell_call",
    driver: "codex",
    sample: shellCommand,
  },
  "codex/exec_command": {
    name: "exec_command",
    driver: "codex",
    sample: shellCommand,
  },
  "claude/Edit": {
    name: "Edit",
    driver: "claude",
    sample: {
      file_path: "/sample/edit.txt",
      old_string: "sample before",
      new_string: "sample after",
      replace_all: true,
    },
    derived: {
      old_string: editSide(".diff-removed", "- "), // U1: empty diff side.
      new_string: editSide(".diff-added", "+ "), // U1: empty diff side.
      replace_all: booleanTag("all"), // U1: true shows the marker.
    },
  },
  "claude/Write": {
    name: "Write",
    driver: "claude",
    sample: { file_path: "/sample/write.txt", content: "sample write content" },
    derived: { content: nonEmptyPreview },
  },
  "claude/TodoWrite": {
    name: "TodoWrite",
    driver: "claude",
    sample: { todos: [{ content: "Sample todo", status: "completed" }] },
    nested: ["todos.0"],
    derived: {
      "todos.0.status": (value) =>
        value === "completed"
          ? { selector: '.todo-status.todo-completed [aria-label="Completed"]' }
          : undefined, // U1: the completed status icon.
    },
  },
  "claude/AskUserQuestion": {
    name: "AskUserQuestion",
    driver: "claude",
    ...question,
  },
  "claude/ExitPlanMode": {
    name: "ExitPlanMode",
    driver: "claude",
    sample: { plan: "Sample plan" },
  },
  "claude/Task": { name: "Task", driver: "claude", sample: task },
  "claude/Agent": {
    name: "Agent",
    driver: "claude",
    sample: { ...task, run_in_background: false },
    derived: { run_in_background: booleanTag("background") },
  },
  "claude/WebSearch": {
    name: "WebSearch",
    driver: "claude",
    sample: { query: "sample web query" },
  },
  "claude/WebFetch": {
    name: "WebFetch",
    driver: "claude",
    sample: {
      url: "https://example.com/sample",
      prompt: "Sample fetch prompt",
    },
  },
  "claude/Bash": {
    name: "Bash",
    driver: "claude",
    sample: { ...shell, timeout: 12000, run_in_background: true },
    derived: {
      timeout, // U3: milliseconds can be displayed in seconds.
      run_in_background: booleanTag("background"), // U1: true shows the marker.
    },
  },
  "claude/Read": {
    name: "Read",
    driver: "claude",
    sample: { file_path: "/sample/read.txt", offset: 7, limit: 3 },
    derived: {
      offset: (value) =>
        typeof value === "number" ? range(value, 3) : undefined,
      limit: (value) =>
        typeof value === "number" ? range(7, value) : undefined,
    },
  },
  "claude/Glob": { name: "Glob", driver: "claude", sample: search },
  "claude/Grep": {
    name: "Grep",
    driver: "claude",
    sample: { ...search, output_mode: "content", "-i": true, "-n": false },
    derived: { "-i": booleanTag("-i"), "-n": booleanTag("-n") },
  },
  "claude/CronDelete": {
    name: "CronDelete",
    driver: "claude",
    sample: { id: "sample-job" },
  },
  "claude/ExitWorktree": {
    name: "ExitWorktree",
    driver: "claude",
    sample: { action: "keep" },
  },
  "claude/ToolSearch": {
    name: "ToolSearch",
    driver: "claude",
    sample: { query: "sample query", max_results: 5 },
  },
  "claude/SendMessage": {
    name: "SendMessage",
    driver: "claude",
    sample: {
      type: "message",
      recipient: "sample-recipient",
      content: "Sample message body",
    },
  },
  "claude/Skill": {
    name: "Skill",
    driver: "claude",
    sample: { skill: "sample-skill", args: "sample arguments" },
    emptyDefaults: ["args"],
  },
  "claude/TaskCreate": {
    name: "TaskCreate",
    driver: "claude",
    specializedLabels: ["activeForm"],
    sample: {
      subject: "Sample subject",
      description: "Sample description",
      activeForm: "Running sample task",
    },
  },
  "claude/TaskUpdate": {
    name: "TaskUpdate",
    driver: "claude",
    specializedLabels: ["activeForm"],
    sample: {
      taskId: "sample-task-id",
      status: "in_progress",
      subject: "Sample subject",
      description: "Sample description",
      activeForm: "Running sample task",
    },
  },
  "claude/TaskOutput": {
    name: "TaskOutput",
    driver: "claude",
    sample: { task_id: "sample-task", block: false, timeout: 23000 },
    derived: {
      block: (value) =>
        value === false ? tag("non-blocking") : value === true ? {} : undefined,
      timeout, // U3: milliseconds can be displayed in seconds.
    },
  },
  "claude/TaskStop": {
    name: "TaskStop",
    driver: "claude",
    sample: { task_id: "sample-task" },
  },
  "claude/TaskGet": {
    name: "TaskGet",
    driver: "claude",
    sample: { taskId: "sample-task-id" },
  },
  "claude/TaskList": {
    name: "TaskList",
    driver: "claude",
    sample: {},
    ctx: {
      streaming: false,
      result: {
        toolUseId: "sample-list",
        content: "",
        toolResult: { tasks: [{ id: "1" }] },
      },
    },
  },
  "claude/TeamCreate": {
    name: "TeamCreate",
    driver: "claude",
    sample: { team_name: "sample-team" },
  },
  "claude/EnterWorktree": {
    name: "EnterWorktree",
    driver: "claude",
    sample: { name: "sample-worktree" },
  },
  "opencode/subagent": {
    name: "subagent",
    driver: "opencode",
    // The subagent tool input in tests/data/opencode/child-approve.sse.ndjson.
    sample: {
      agent: "general",
      description: "test subtask",
      prompt: "run command echo hello-child",
    },
  },
  // tests/data/opencode/failed-tool.sse.ndjson, session.tool.called
  "opencode/read": {
    name: "read",
    driver: "opencode",
    sample: { path: "nonexistent-file-for-fixture.txt" },
  },
  // tests/data/opencode/write-edit.sse.ndjson, session.tool.called
  "opencode/write": {
    name: "write",
    driver: "opencode",
    sample: { path: "notes.txt", content: "hello world" },
    derived: { content: nonEmptyPreview },
  },
  // tests/data/opencode/write-edit.sse.ndjson, session.tool.called
  "opencode/edit": {
    name: "edit",
    driver: "opencode",
    sample: { path: "notes.txt", oldString: "world", newString: "opencode" },
    derived: {
      oldString: editSide(".diff-removed", "- "),
      newString: editSide(".diff-added", "+ "),
    },
  },
  // OpenCode v2.5.1 packages/core/src/tool/plugin/patch.ts (Input)
  "opencode/patch": {
    name: "patch",
    driver: "opencode",
    sample: { patchText: samplePatch },
    derived: {
      patchText: (value) =>
        preview(
          value === samplePatch
            ? "*** Add File: sample.txt\n+sample patch content"
            : value,
        ),
    },
  },
  // OpenCode v2.5.1 packages/core/src/tool/plugin/glob.ts (Input)
  "opencode/glob": {
    name: "glob",
    driver: "opencode",
    sample: { pattern: "**/*.txt", path: "docs" },
  },
  // OpenCode v2.5.1 packages/core/src/tool/plugin/grep.ts (Input)
  "opencode/grep": {
    name: "grep",
    driver: "opencode",
    sample: { pattern: "hello", path: "docs", include: "*.txt" },
    derived: {
      include: (value) =>
        typeof value === "string" && value.trim()
          ? tag(`include ${value}`)
          : undefined,
    },
  },
  "opencode/skill": {
    name: "skill",
    driver: "opencode",
    sample: { id: "sample-skill" },
  },
  "opencode/todowrite": {
    name: "todowrite",
    driver: "opencode",
    sample: {
      todos: [
        { content: "Example todo", status: "cancelled", priority: "low" },
      ],
    },
    remainder: ["todos"],
  },
  // OpenCode v2.5.1 packages/core/src/tool/plugin/webfetch.ts (Input)
  "opencode/webfetch": {
    name: "webfetch",
    driver: "opencode",
    sample: { url: "https://example.com/notes" },
  },
  // OpenCode v2.5.1 packages/core/src/tool/plugin/websearch.ts (Input)
  "opencode/websearch": {
    name: "websearch",
    driver: "opencode",
    sample: { query: "sample web search" },
  },
  // OpenCode v2.5.1 packages/core/src/codemode/tool.ts (execute)
  "opencode/execute": {
    name: "execute",
    driver: "opencode",
    sample: { code: 'console.log("sample script")' },
  },
  "copilot/task": { name: "task", driver: "copilot", sample: task },
  "copilot/bash": { name: "bash", driver: "copilot", sample: shell },
  "copilot/view": {
    name: "view",
    driver: "copilot",
    sample: { path: "/sample/view.txt", view_range: [17, 21] },
  },
  "copilot/glob": { name: "glob", driver: "copilot", sample: search },
  "copilot/grep": {
    name: "grep",
    driver: "copilot",
    sample: { pattern: "sample-pattern", paths: ["/sample/a", "/sample/b"] },
  },
  "copilot/stop_bash": {
    name: "stop_bash",
    driver: "copilot",
    sample: { shellId: "sample-shell" },
  },
  "copilot/skill": {
    name: "skill",
    driver: "copilot",
    sample: { skill: "sample-skill" },
  },
  "copilot/report_intent": {
    name: "report_intent",
    driver: "copilot",
    sample: { intent: "Sample intent" },
  },
  "pi/bash": { name: "bash", driver: "pi", sample: { command: shell.command } },
  // tests/data/opencode/shell.sse.ndjson, session.tool.called
  "opencode/shell": {
    name: "shell",
    driver: "opencode",
    sample: { command: "echo hello-shell" },
  },
  "pi/read": {
    name: "read",
    driver: "pi",
    sample: { path: "/sample/read.txt" },
  },
  "pi/write": {
    name: "write",
    driver: "pi",
    sample: { path: "/sample/write.txt", content: "sample file content" },
    derived: { content: nonEmptyPreview },
  },
  "pi/edit": {
    name: "edit",
    driver: "pi",
    sample: {
      path: "/sample/edit.txt",
      edits: [{ oldText: "old", newText: "new" }],
    },
    nested: ["edits.0"],
    derived: {
      "edits.0.oldText": editSide(".diff-removed", "- "),
      "edits.0.newText": editSide(".diff-added", "+ "),
    },
  },
  "pi/grep": { name: "grep", driver: "pi", sample: search },
  "pi/find": {
    name: "find",
    driver: "pi",
    sample: { pattern: "*.sample", path: "/sample/search" },
  },
  "pi/ls": { name: "ls", driver: "pi", sample: { path: "/sample/search" } },
  "agy/run_command": {
    name: "run_command",
    driver: "agy",
    sample: {
      CommandLine: shell.command,
      WaitMsBeforeAsync: 5000,
      toolSummary: "Echo sample",
    },
    derived: {
      WaitMsBeforeAsync: (value) =>
        typeof value === "number" ? {} : undefined,
    },
  },
  "agy/read_file": {
    name: "read_file",
    driver: "agy",
    sample: { Path: "/sample/read.txt" },
  },
  "agy/write_file": {
    name: "write_file",
    driver: "agy",
    sample: {
      Path: "/sample/write.txt",
      Content: "sample content\n",
      Overwrite: true,
    },
    derived: { Content: nonEmptyPreview, Overwrite: booleanTag("overwrite") },
  },
  "agy/edit_file": {
    name: "edit_file",
    driver: "agy",
    sample: {
      Path: "/sample/edit.txt",
      Target: "old line",
      Replacement: "new line",
    },
    derived: {
      Target: editSide(".diff-removed", "- "),
      Replacement: editSide(".diff-added", "+ "),
    },
  },
  "agy/search_web": {
    name: "search_web",
    driver: "agy",
    sample: { query: "sample search query" },
  },
  "agy/update_steps": {
    name: "update_steps",
    driver: "agy",
    sample: { steps: [{ title: "Sample step", status: "done" }] },
    nested: ["steps.0"],
    derived: {
      "steps.0.status": (value) =>
        value === "done"
          ? { selector: '.todo-status.todo-completed [aria-label="Completed"]' }
          : undefined,
    },
  },
  "agy/ask_question": {
    name: "ask_question",
    driver: "agy",
    sample: {
      questions: [
        {
          question: "Which sample color?",
          options: ["Sample blue", "Sample red"],
          is_multi_select: false,
        },
      ],
    },
    nested: ["questions.0"],
    derived: {
      "questions.0.is_multi_select": (value) =>
        value === true
          ? { selector: ".ask-multi-hint", text: "Multiple selections allowed" }
          : value === false
            ? {}
            : undefined,
    },
  },
  "agy/invoke_subagent": {
    name: "invoke_subagent",
    driver: "agy",
    sample: {
      TypeName: "research",
      Role: "Sample Researcher",
      Prompt: "Sample subagent prompt",
      Workspace: "inherit",
    },
    derived: {
      Workspace: (value) =>
        value === "inherit"
          ? {}
          : value === "branch" || value === "share"
            ? tag(`${value} workspace`)
            : undefined,
    },
  },
  "agy/send_message": {
    name: "send_message",
    driver: "agy",
    sample: { Recipient: "sample-conversation-id", Message: "Sample message" },
  },
  "agy/manage_task": {
    name: "manage_task",
    driver: "agy",
    sample: {
      Action: "send_input",
      TaskId: "sample-conv/task-1",
      Input: "sample input\n",
    },
    derived: { Input: nonEmptyPreview },
  },
  "agy/manage_subagents": {
    name: "manage_subagents",
    driver: "agy",
    sample: { Action: "list" },
  },
  "agy/schedule": {
    name: "schedule",
    driver: "agy",
    sample: {
      Prompt: "Sample timer prompt",
      DurationSeconds: 60,
      CronExpression: "*/5 * * * *",
      MaxIterations: 3,
      TimerCondition: "any",
      IsDaemon: true,
      ExactTiming: true,
    },
    derived: {
      DurationSeconds: (value) =>
        typeof value === "number" ? tag(`${value}s`) : undefined,
      MaxIterations: (value) =>
        typeof value === "number" ? tag(`max ${value}`) : undefined,
      IsDaemon: booleanTag("daemon"),
      ExactTiming: booleanTag("exact"),
    },
  },
  "agy/generate_image": {
    name: "generate_image",
    driver: "agy",
    sample: {
      Prompt: "Sample image prompt",
      ImageName: "sample-image",
      ImagePaths: ["/sample/ref.png"],
      AspectRatio: "16:9",
    },
  },
  "agy/define_subagent": {
    name: "define_subagent",
    driver: "agy",
    sample: {
      Name: "sample-agent",
      Description: "Sample description",
      SystemPrompt: "Sample system prompt",
      EnableWriteTools: true,
      EnableMCPTools: true,
      EnableSubagentTools: true,
    },
    derived: {
      EnableWriteTools: booleanTag("write"),
      EnableMCPTools: booleanTag("MCP"),
      EnableSubagentTools: booleanTag("subagents"),
    },
  },
  "cydo:Bash": { name: "Bash", toolServer: "cydo", sample: shell },
  "cydo:UnsandboxedCommand": {
    name: "UnsandboxedCommand",
    toolServer: "cydo",
    sample: { ...shell, cwd: "/sample/workspace", timeout: 37 },
    derived: {
      // Seconds share Bash's tag.
      timeout: (value) =>
        timeout(typeof value === "number" ? value * 1000 : value),
    },
    remainder: ["cwd"],
  },
  "cydo:WaitUntil": {
    name: "WaitUntil",
    toolServer: "cydo",
    sample: { ...shell, interval: 60, timeout: 120 },
    derived: {
      interval: (value) =>
        typeof value === "number"
          ? tag(
              value === 0
                ? "default interval"
                : `every ${formatDuration(value)}`,
            )
          : undefined,
      timeout: (value) =>
        value === 0
          ? {
              ...tag("every 1m"),
              absent: ".tool-subtitle-tag ~ .tool-subtitle-tag",
            }
          : typeof value === "number"
            ? tag(`timeout ${formatDuration(value)}`)
            : undefined,
    },
  },
  "cydo:AskUserQuestion": {
    name: "AskUserQuestion",
    toolServer: "cydo",
    ...question,
  },
  "cydo:CreateTask": {
    name: "CreateTask",
    toolServer: "cydo",
    sample: {
      title: "Sample title",
      prompt: "Sample task prompt",
      entry_point: "sample-entry",
      start: true,
    },
    emptyDefaults: ["title", "entry_point"],
    derived: {
      start: (value) =>
        value === true
          ? tag("started")
          : value === false
            ? tag("draft")
            : undefined,
    },
  },
  "cydo:Ask": {
    name: "Ask",
    toolServer: "cydo",
    sample: { message: "Sample question", tid: 12 },
    derived: { tid: (value) => (typeof value === "number" ? {} : undefined) },
  },
  "cydo:Answer": {
    name: "Answer",
    toolServer: "cydo",
    sample: { message: "Sample answer", qid: 12 },
  },
  "cydo:Request": {
    name: "Request",
    toolServer: "cydo",
    sample: { to: "sample-recipient", message: "Sample request" },
  },
  "cydo:Task": {
    name: "Task",
    toolServer: "cydo",
    sample: {
      tasks: [
        {
          task_type: "research",
          description: "Sample task description",
          prompt: "Sample task prompt",
        },
      ],
    },
    nested: ["tasks.0"],
  },
  "cydo:Handoff": {
    name: "Handoff",
    toolServer: "cydo",
    sample: {
      prompt: "Sample handoff prompt",
      continuation: "Sample continuation",
    },
  },
  "cydo:SwitchMode": {
    name: "SwitchMode",
    toolServer: "cydo",
    sample: { continuation: "Sample continuation" },
  },
};
