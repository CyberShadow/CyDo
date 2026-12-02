import type { toolInputView } from "../components/ToolCall";

export interface ToolInputFixture {
  name: string;
  driver?: string;
  toolServer?: string;
  sample: Record<string, unknown>;
  nested?: string[];
  remainder?: string[];
  derived?: Record<string, (value: unknown) => DerivedRendering | undefined>;
  ctx?: Parameters<typeof toolInputView>[4];
}

interface DerivedRendering {
  selector: string;
  text?: string;
  absent?: string;
}

const tag = (text: string): DerivedRendering => ({
  selector: ".tool-subtitle-tag",
  text,
});

const matchingTag = (accepted: unknown, label: string) => (value: unknown) =>
  value === accepted ? tag(label) : undefined;

const preview = (value: unknown): DerivedRendering | undefined =>
  typeof value === "string"
    ? { selector: "pre.write-content", text: value }
    : undefined;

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
const samplePatchSection = "*** Add File: sample.txt\n+sample patch content";

export const applyPatchCompetingAliases = {
  input: "--- /first.txt\n+++ /first.txt\n@@ -1,2 +1,2 @@\n-old\n+new",
  patchText:
    "*** Begin Patch\n*** Add File: /second.txt\n+second\n*** End Patch",
};

const shell = {
  command: "echo sample-command",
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
          ? preview(value === samplePatch ? samplePatchSection : value)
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
    sample: { cell_id: "sample-cell" },
  },
  "codex/webSearch": {
    name: "webSearch",
    driver: "codex",
    sample: { query: "sample web query" },
  },
  "codex/commandExecution": {
    name: "commandExecution",
    driver: "codex",
    sample: shell,
  },
  "codex/local_shell_call": {
    name: "local_shell_call",
    driver: "codex",
    sample: shell,
  },
  "codex/exec_command": {
    name: "exec_command",
    driver: "codex",
    sample: shell,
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
      replace_all: matchingTag(true, "all"), // U1: true shows the marker.
    },
  },
  "claude/Write": {
    name: "Write",
    driver: "claude",
    sample: { file_path: "/sample/write.txt", content: "sample write content" },
    derived: { content: preview }, // U1: empty file content.
  },
  "claude/TodoWrite": {
    name: "TodoWrite",
    driver: "claude",
    sample: { todos: [{ content: "Sample todo", status: "completed" }] },
    nested: ["todos.0"],
    derived: {
      "todos.0.status": (value) =>
        value === "completed"
          ? { selector: ".todo-status.todo-completed", text: "✓" }
          : undefined, // U1: the completed status glyph.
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
    sample: { prompt: "Sample agent prompt", agent_type: "sample-agent" },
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
      run_in_background: matchingTag(true, "background"), // U1: true shows the marker.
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
  "claude/Grep": { name: "Grep", driver: "claude", sample: search },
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
  },
  "claude/TaskCreate": {
    name: "TaskCreate",
    driver: "claude",
    sample: {
      subject: "Sample subject",
      description: "Sample description",
      activeForm: "Running sample task",
    },
  },
  "claude/TaskUpdate": {
    name: "TaskUpdate",
    driver: "claude",
    sample: {
      taskId: "sample-task-id",
      status: "in_progress",
      subject: "Sample subject",
      description: "Sample description",
      activeForm: "Running sample task",
    },
    derived: {
      status: (value) => {
        switch (value) {
          case "pending":
            return { selector: ".todo-status.todo-pending", text: "○" };
          case "in_progress":
            return { selector: ".todo-status.todo-in_progress", text: "▶" };
          case "completed":
            return { selector: ".todo-status.todo-completed", text: "✓" };
          case "deleted":
            return { selector: ".field-value", text: "(deleted)" };
          default:
            return undefined;
        }
      },
    },
  },
  "claude/TaskOutput": {
    name: "TaskOutput",
    driver: "claude",
    sample: { task_id: "sample-task", block: false, timeout: 23000 },
    derived: {
      block: matchingTag(false, "non-blocking"), // U1: false shows the marker.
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
  "copilot/task": { name: "task", driver: "copilot", sample: task },
  "copilot/bash": { name: "bash", driver: "copilot", sample: shell },
  "copilot/view": {
    name: "view",
    driver: "copilot",
    sample: { path: "/sample/view.txt", view_range: [17, 21] },
  },
  "copilot/glob": { name: "glob", driver: "copilot", sample: search },
  "copilot/grep": { name: "grep", driver: "copilot", sample: search },
  "copilot/report_intent": {
    name: "report_intent",
    driver: "copilot",
    sample: { intent: "Sample intent" },
  },
  "agy/run_command": {
    name: "run_command",
    driver: "agy",
    sample: {
      CommandLine: "echo sample-command",
      toolSummary: "Sample shell description",
      IsDaemon: true,
    },
    derived: {
      IsDaemon: matchingTag(true, "daemon"),
    },
  },
  "agy/read_file": {
    name: "read_file",
    driver: "agy",
    sample: { Path: "/sample/read.txt", StartLine: 7, EndLine: 9 },
    derived: {
      StartLine: (value) =>
        typeof value === "number"
          ? { selector: ".tool-subtitle", text: `(${value}–9)` }
          : undefined,
      EndLine: (value) =>
        typeof value === "number"
          ? { selector: ".tool-subtitle", text: `(7–${value})` }
          : undefined,
    },
  },
  "agy/edit_file": {
    name: "edit_file",
    driver: "agy",
    sample: {
      Path: "/sample/edit.txt",
      Target: "sample before",
      Replacement: "sample after",
    },
    derived: {
      Target: editSide(".diff-removed", "- "),
      Replacement: editSide(".diff-added", "+ "),
    },
  },
  "agy/write_file": {
    name: "write_file",
    driver: "agy",
    sample: {
      Path: "/sample/write.txt",
      Content: "sample write content",
      Overwrite: true,
    },
    derived: {
      Content: preview,
      Overwrite: matchingTag(true, "overwrite"),
    },
  },
  "agy/grep_search": {
    name: "grep_search",
    driver: "agy",
    sample: {
      Query: "sample-pattern",
      SearchPath: "/sample/search",
    },
  },
  "agy/find_by_name": {
    name: "find_by_name",
    driver: "agy",
    sample: {
      Pattern: "*.sample",
      SearchDirectory: "/sample/search",
    },
  },
  "agy/list_dir": {
    name: "list_dir",
    driver: "agy",
    sample: { DirectoryPath: "/sample/dir" },
  },
  "agy/update_steps": {
    name: "update_steps",
    driver: "agy",
    sample: { steps: [{ title: "Sample step", status: "done" }] },
    nested: ["steps.0"],
    derived: {
      "steps.0.status": (value) =>
        value === "done"
          ? { selector: ".todo-status.todo-completed", text: "✓" }
          : undefined,
    },
  },
  "agy/ask_question": {
    name: "ask_question",
    driver: "agy",
    sample: {
      questions: [
        {
          question: "Which sample option?",
          is_multi_select: true,
          options: ["Sample option"],
        },
      ],
    },
    nested: ["questions.0"],
    derived: {
      "questions.0.is_multi_select": (value: unknown) =>
        value === true
          ? { selector: ".ask-multi-hint", text: "Multiple selections allowed" }
          : undefined,
    },
  },
  "agy/invoke_subagent": {
    name: "invoke_subagent",
    driver: "agy",
    sample: {
      TypeName: "research",
      Role: "Sample researcher",
      Prompt: "Sample agent prompt",
    },
  },
  "agy/send_message": {
    name: "send_message",
    driver: "agy",
    sample: {
      Recipient: "sample-recipient",
      Message: "Sample message body",
    },
  },
  "agy/search_web": {
    name: "search_web",
    driver: "agy",
    sample: { query: "sample web query" },
  },
  "agy/read_url_content": {
    name: "read_url_content",
    driver: "agy",
    sample: { Url: "https://example.com/sample" },
  },
  "agy/manage_task": {
    name: "manage_task",
    driver: "agy",
    sample: { Action: "status", TaskId: "sample-task" },
  },
  "agy/manage_subagents": {
    name: "manage_subagents",
    driver: "agy",
    sample: { Action: "list" },
  },
  "cydo:Bash": { name: "Bash", toolServer: "cydo", sample: shell },
  "cydo:UnsandboxedCommand": {
    name: "UnsandboxedCommand",
    toolServer: "cydo",
    sample: { ...shell, cwd: "/sample/workspace", timeout: 37 },
    remainder: ["cwd"],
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
    },
  },
  "cydo:Ask": {
    name: "Ask",
    toolServer: "cydo",
    sample: { message: "Sample question" },
  },
  "cydo:Answer": {
    name: "Answer",
    toolServer: "cydo",
    sample: { message: "Sample answer" },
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
