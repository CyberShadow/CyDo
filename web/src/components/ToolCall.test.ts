import { withQuestionEvent } from "../routing";
// @vitest-environment jsdom
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from "vitest";
import { h } from "preact";
import { HighlightGateContext } from "../highlight";
import { ApplyPatchChanges } from "./FileChangeRow";
import {
  decodeCodexFileChange,
  getApplyPatchFileChanges,
  getNormalizedFilePaths,
} from "../lib/fileChanges";
import {
  applyPatchCompetingAliases,
  opencodeMultiFilePatch,
  opencodeRenamePatch,
  toolInputFixtures,
  type ToolInputFixture,
} from "../test-support/toolInputFixtures";
import {
  opencodeEditResult,
  opencodeShellExit,
  opencodeShellSemantic,
} from "../test-support/toolResultFixtures";
import { LocalFileContext } from "./LocalFileContext";
import { withTaskLinks } from "../test-support/taskLinks";
import { act } from "preact/test-utils";
import renderToString from "preact-render-to-string";
import { toolProgram, analyzeEmbedded } from "../lib/embeddedFlow";
import {
  parseShellSemantic,
  type ShellSemanticResult,
  type ShellStart,
} from "../lib/shellSemantic";
import * as shellParser from "../lib/shellParser";
import type { ParseResult } from "../lib/shellParser";
import styles from "../styles.css?raw";
import check14Icon from "../icons/check-14.svg?raw";
import close14Icon from "../icons/close-14.svg?raw";
import play14Icon from "../icons/play-14.svg?raw";
import todoPendingIcon from "../icons/todo-pending.svg?raw";
import todoSkippedIcon from "../icons/todo-skipped.svg?raw";
import disclosureClosed from "../icons/disclosure-closed.svg?raw";
import disclosureOpen from "../icons/disclosure-open.svg?raw";
import { configureTreeSitterAssets } from "../lib/treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { isAskBlock, readAskUserQuestion } from "../askUserQuestion";
import { toolInput } from "../toolInput";
import {
  getCydoTaskResultItems,
  unknownToolResultFields,
} from "../toolResultFields";
import type { AskData, AskQuestionData } from "../generated/protocol";
import type { AskUserQuestionAnswer } from "../protocol";
import type { TypeInfo } from "../useSessionManager";
import {
  makeTaskState,
  type Block,
  type ItemEnrichment,
  type ToolResult,
} from "../types";
import {
  actPoll,
  actStep,
  ownedRoots,
  stepAfterReady,
} from "../test-support/preactAct";
import { PermissionPromptForm } from "./PermissionPromptForm";
import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";
import {
  TaskWaitingView,
  ToolCall,
  callTarget,
  codexAgentStatesKind,
  decodeAgentsStates,
  formatCydoTaskResultItem,
  operationResultKind,
  resolveResultKind,
  toolInputView,
  toolResultDefaultOpen,
  toolViews,
} from "./ToolCall";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

afterEach(() => {
  vi.restoreAllMocks();
});

function deferred<T>(): {
  promise: Promise<T>;
  resolve(value: T): void;
  reject(reason: unknown): void;
} {
  let resolvePromise!: (value: T) => void;
  let rejectPromise!: (reason: unknown) => void;
  const promise = new Promise<T>((resolve, reject) => {
    resolvePromise = resolve;
    rejectPromise = reject;
  });
  return {
    promise,
    resolve: resolvePromise,
    reject: rejectPromise,
  };
}

function successfulParse(source: string): ParseResult {
  return {
    ok: true,
    document: {
      source,
      program: {
        kind: "program",
        span: { start: 0, end: source.length },
        children: [],
        boundaries: [],
      },
      commands: [],
      redirects: [],
    },
  };
}

let useRealShellSemantic = false;

vi.mock("../lib/shellSemantic", async () => {
  const actual = await vi.importActual<typeof import("../lib/shellSemantic")>(
    "../lib/shellSemantic",
  );
  return {
    ...actual,
    useShellSemantic(command: string | null | undefined, start?: ShellStart) {
      const real = actual.useShellSemantic(
        useRealShellSemantic ? (command ?? null) : null,
        start,
      );
      if (useRealShellSemantic) return real;
      if (!command) return null;
      if (command.startsWith("cat > README.md <<EOF")) {
        const writeResult: ShellSemanticResult = {
          ok: true,
          value: { kind: "write", command },
        };
        return writeResult;
      }
      if (command.startsWith("cat > /tmp/a/output.svg <<'EOF'")) {
        const writeResult: ShellSemanticResult = {
          ok: true,
          value: { kind: "write", command },
        };
        return writeResult;
      }
      if (command.startsWith("python - <<'PY'")) {
        return {
          ok: false,
          code: "unsupported_command",
          reason: "unsupported heredoc command",
        } satisfies ShellSemanticResult;
      }
      if (command === "cat unplanned.txt") {
        const unplanned: ShellSemanticResult = {
          ok: true,
          value: { kind: "output", command, output: [] },
        };
        return unplanned;
      }
      if (command.startsWith("git log -p")) {
        const diffResult: ShellSemanticResult = {
          ok: true,
          value: {
            kind: "output",
            command,
            output: [{ kind: "diff" }],
          },
        };
        return diffResult;
      }
      return null;
    },
  };
});

function makeResult(
  overrides: Partial<ToolResult>,
  content: ToolResult["content"] = "",
): ToolResult {
  return {
    toolUseId: "tool-1",
    content,
    ...overrides,
  };
}

function renderClaudeBashEditDiff(editDiff: unknown = bashEditDiff): string {
  return renderToString(
    h(ToolCall, {
      name: "Bash",
      driver: "claude",
      toolUseId: "bash-edit-diff-1",
      input: { command: "git diff" },
      result: makeResult({ toolResult: { bashEditDiff: editDiff } }),
      onViewFile: () => {},
    }),
  );
}

describe("CyDo task result helpers", () => {
  it.each([
    { tasks: [3], status: "running" },
    { qid: 5, tid: 2, status: "delivered" },
  ])("unwraps a backgrounded $status outcome", (result) => {
    const note = "This call was manually backgrounded by the user.";
    expect(
      getCydoTaskResultItems(makeResult({}, JSON.stringify({ result, note }))),
    ).toEqual([{ ...result, note }]);
  });

  it("puts the interruption before the nested outcome", () => {
    const interruption = "This call was manually backgrounded by the user.";
    const result = {
      tasks: [3],
      status: "in_progress",
      note: "Sub-task 3 has started.",
    };
    expect(
      getCydoTaskResultItems(
        makeResult({ toolResult: { result, interruption } }),
      ),
    ).toEqual([{ interruption }, result]);
  });

  it("keeps the interruption when there is no remaining outcome", () => {
    const interruption = "This call was manually backgrounded by the user.";
    expect(
      getCydoTaskResultItems(makeResult({ toolResult: { interruption } })),
    ).toEqual([{ interruption }]);
  });

  it("shows a delivery note for outstanding work without an own outcome", () => {
    const interruption =
      "This call returned early so you can reply to a pending question that a task you are waiting on needs.";
    const note =
      "Results of your outstanding sub-tasks and questions will be returned by a later blocking Ask or Answer call.";
    expect(
      getCydoTaskResultItems(
        makeResult({ toolResult: { interruption, note } }),
      ),
    ).toEqual([{ interruption }, { note }]);
  });

  it("prefers structured tool results over content text", () => {
    const items = getCydoTaskResultItems(
      makeResult(
        {
          toolResult: {
            tasks: [{ status: "success", tid: 2, summary: "from-tool-result" }],
          },
        },
        "not json",
      ),
    );

    expect(items).toEqual([
      { status: "success", tid: 2, summary: "from-tool-result" },
    ]);
  });

  it("accepts question results directly from toolResult", () => {
    const items = getCydoTaskResultItems(
      makeResult(
        {
          toolResult: {
            status: "question",
            tid: 2,
            qid: 1,
            message: "what approach should I use?",
          },
        },
        "",
      ),
    );

    expect(items).toEqual([
      {
        status: "question",
        tid: 2,
        qid: 1,
        message: "what approach should I use?",
      },
    ]);
  });

  it("unwraps structuredContent wrappers in toolResult", () => {
    const items = getCydoTaskResultItems(
      makeResult(
        {
          toolResult: {
            content:
              '{"status":"question","tid":2,"qid":1,"message":"what approach should I use?"}',
            structuredContent: {
              status: "question",
              tid: 2,
              qid: 1,
              message: "what approach should I use?",
            },
          },
        },
        "",
      ),
    );

    expect(items).toEqual([
      {
        status: "question",
        tid: 2,
        qid: 1,
        message: "what approach should I use?",
      },
    ]);
  });

  it("falls back to outer JSON text when structured data is absent", () => {
    const items = getCydoTaskResultItems(
      makeResult({}, [
        {
          type: "text",
          text: '{"tasks":[{"status":"success","tid":2,"summary":"from-text"}]}',
        },
      ]),
    );

    expect(items).toEqual([
      { status: "success", tid: 2, summary: "from-text" },
    ]);
  });

  it("falls back to text when toolResult is only a content wrapper", () => {
    const items = getCydoTaskResultItems(
      makeResult(
        {
          toolResult: {
            content:
              '{"tasks":[{"status":"success","tid":2,"summary":"from-wrapper-content"}]}',
          },
        },
        [
          {
            type: "text",
            text: '{"tasks":[{"status":"success","tid":2,"summary":"from-result-content"}]}',
          },
        ],
      ),
    );

    expect(items).toEqual([
      { status: "success", tid: 2, summary: "from-result-content" },
    ]);
  });

  it("keeps nested JSON-looking summary text literal", () => {
    const item = formatCydoTaskResultItem({
      status: "success",
      tid: 2,
      summary: '{"qid":3,"message":"**Summary**\\n\\nHello"}',
    });

    expect(item.text).toBe('{"qid":3,"message":"**Summary**\\n\\nHello"}');
  });

  it.each([
    [
      {
        error: "task failed",
        message: "other text",
        summary: "expected marker",
      },
      "task failed",
    ],
    [{ message: "other text", summary: "expected marker" }, "other text"],
    [{ summary: "expected marker", result: "fallback" }, "expected marker"],
    [{ summary: "", note: "Read the output file." }, "Read the output file."],
    [{ summary: null, note: "Read the output file." }, "Read the output file."],
  ])("selects the displayed Task result text from %j", (fields, text) => {
    expect(formatCydoTaskResultItem(fields).text).toBe(text);
  });

  it("renders structured errors through the typed path", () => {
    const item = formatCydoTaskResultItem({
      status: "error",
      tid: 2,
      error: "task failed",
      summary: "task failed",
    });

    expect(item.text).toBeNull();
    expect(item.fields).toEqual({
      status: "error",
      tid: 2,
      summary: "task failed",
      error: "task failed",
    });
  });
});

function renderBashInput(input: Record<string, unknown>): string {
  return renderToString(
    h(ToolCall, {
      name: "Bash",
      driver: "claude",
      toolUseId: "tool-1",
      input,
      result: undefined,
    }),
  );
}

function renderCodexFileChangeInput(
  changes: Array<Record<string, unknown>>,
): string {
  return renderToString(
    h(ToolCall, {
      name: "fileChange",
      driver: "codex",
      toolUseId: "tool-fc1",
      input: { changes },
      result: undefined,
    }),
  );
}

function fieldLabels(root: HTMLElement): string[] {
  return Array.from(
    root.querySelectorAll(".field-label"),
    (label) => label.textContent,
  );
}

function fieldRows(root: HTMLElement, key: string): Element[] {
  return Array.from(root.querySelectorAll(".field-label"))
    .filter((label) => label.textContent === key + ":")
    .map((label) => label.parentElement!);
}

function inputLeaves(
  value: unknown,
  path: string[] = [],
): Array<[string[], unknown]> {
  if (value === null || typeof value !== "object") return [[path, value]];
  return Object.entries(value).flatMap(([key, child]) =>
    inputLeaves(child, [...path, key]),
  );
}

function inputObject(
  input: Record<string, unknown>,
  path: string[],
): Record<string, unknown> {
  return path.reduce(
    (value, key) => value[key] as Record<string, unknown>,
    input,
  );
}

describe("default visibility", () => {
  const roots = ownedRoots();

  const expectedInputOpen: Record<string, boolean> = {
    "agy/ask_question": true,
    "agy/define_subagent": true,
    "agy/edit_file": true,
    "agy/generate_image": true,
    "agy/invoke_subagent": true,
    "agy/manage_subagents": false,
    "agy/manage_task": true,
    "agy/read_file": false,
    "agy/run_command": true,
    "agy/schedule": true,
    "agy/search_web": false,
    "agy/send_message": true,
    "agy/update_steps": true,
    "agy/write_file": true,
    "claude/Agent": true,
    "claude/AskUserQuestion": false,
    "claude/Bash": true,
    "claude/CronDelete": false,
    "claude/Edit": true,
    "claude/EnterWorktree": false,
    "claude/ExitPlanMode": true,
    "claude/ExitWorktree": false,
    "claude/Glob": false,
    "claude/Grep": false,
    "claude/Read": false,
    "claude/SendMessage": true,
    "claude/Skill": false,
    "claude/Task": true,
    "claude/TaskCreate": true,
    "claude/TaskGet": false,
    "claude/TaskList": false,
    "claude/TaskOutput": false,
    "claude/TaskStop": false,
    "claude/TaskUpdate": true,
    "claude/TeamCreate": false,
    "claude/TodoWrite": true,
    "claude/ToolSearch": false,
    "claude/WebFetch": true,
    "claude/WebSearch": false,
    "claude/Write": true,
    "codex/apply_patch": true,
    "codex/closeAgent": false,
    "codex/commandExecution": true,
    "codex/exec": true,
    "codex/exec_command": true,
    "codex/fileChange": true,
    "codex/followupTask": false,
    "codex/interruptAgent": false,
    "codex/local_shell_call": true,
    "codex/resumeAgent": false,
    "codex/sendInput": false,
    "codex/sendMessage": false,
    "codex/spawnAgent": false,
    "codex/subAgentActivity": false,
    "codex/wait": false,
    "codex/webSearch": false,
    "copilot/bash": true,
    "copilot/glob": false,
    "copilot/grep": false,
    "copilot/report_intent": false,
    "copilot/skill": false,
    "copilot/stop_bash": false,
    "copilot/task": true,
    "copilot/view": false,
    "cydo:Answer": true,
    "cydo:Ask": true,
    "cydo:AskUserQuestion": false,
    "cydo:Bash": true,
    "cydo:CreateTask": true,
    "cydo:Handoff": true,
    "cydo:Request": true,
    "cydo:SwitchMode": false,
    "cydo:Task": true,
    "cydo:UnsandboxedCommand": true,
    "cydo:WaitUntil": false,
    "opencode/shell": true,
    "opencode/subagent": true,
    "opencode/edit": true,
    "opencode/execute": true,
    "opencode/glob": false,
    "opencode/grep": false,
    "opencode/patch": true,
    "opencode/read": false,
    "opencode/skill": false,
    "opencode/todowrite": false,
    "opencode/webfetch": false,
    "opencode/websearch": false,
    "opencode/write": true,
    "pi/bash": true,
    "pi/edit": true,
    "pi/find": false,
    "pi/grep": false,
    "pi/ls": false,
    "pi/read": false,
    "pi/write": true,
  };

  it("specifies the input default for every registered input view", () => {
    expect(Object.keys(expectedInputOpen).sort()).toEqual(
      Object.keys(toolViews)
        .filter((key) => toolViews[key]!.input !== undefined)
        .sort(),
    );
  });

  it.each(Object.entries(expectedInputOpen))(
    "%s opens its sample input by default: %s",
    (key, open) => {
      const { name, toolServer, driver, sample, ctx } = toolInputFixtures[key]!;
      const view = toolInputView(
        name,
        toolServer,
        driver,
        sample,
        ctx ?? { streaming: name === "AskUserQuestion" },
      );
      expect(view.inputOpen).toBe(open);
    },
  );

  it.each([
    [
      "before a result",
      { message: "Sample question", tid: 12 },
      undefined,
      true,
    ],
    [
      "after a result",
      { message: "Sample question", tid: 12 },
      makeResult({}, "Reply"),
      true,
    ],
    ["with only a target", { tid: 12 }, undefined, false],
  ] as const)(
    "sets the CyDo Ask input default %s",
    (_, input, result, open) => {
      expect(
        toolInputView("Ask", "cydo", undefined, input, {
          streaming: false,
          result,
        }).inputOpen,
      ).toBe(open);
    },
  );

  it("opens WaitUntil input with an unconsumed argument", () => {
    const view = toolInputView(
      "WaitUntil",
      "cydo",
      undefined,
      { command: "true", interval: 60, timeout: 120, extra: "value" },
      { streaming: false },
    );
    expect(view.inputOpen).toBe(true);
  });

  it.each([
    { input: { extra: "value" }, open: true },
    { input: {}, open: false },
  ])("sets the generic input default for $input", ({ input, open }) => {
    const view = toolInputView("example", "fixture", undefined, input, {
      streaming: false,
    });
    expect(view.inputOpen).toBe(open);
  });

  describe.each([
    { label: "Claude", driver: "claude" },
    { label: "CyDo", toolServer: "cydo" },
  ])("$label AskUserQuestion", ({ label: _label, ...identity }) => {
    const questions = [
      {
        question: "Which region?",
        header: "Region",
        multiSelect: false,
        options: [{ label: "West", description: "" }],
      },
    ];
    const result = makeResult({}, "West");

    it("opens pending questions when an unconsumed argument is present", () => {
      const view = toolInputView(
        "AskUserQuestion",
        identity.toolServer,
        identity.driver,
        { questions, extra: "value" },
        { streaming: false, ask: { questions } },
      );
      expect(view.inputOpen).toBe(true);
    });

    function renderQuestion(root: HTMLDivElement, answer?: ToolResult) {
      roots.render(
        h(ToolCall, {
          ...identity,
          name: "AskUserQuestion",
          input: { questions },
          ask: { questions, answers: answer ? [{ joined: "West" }] : [] },
          result: answer,
        }),
        root,
      );
    }

    it("opens the input with its answer when the result arrives", () => {
      const root = roots.create();
      renderQuestion(root);
      const header = root.querySelector(".tool-header")!;
      expect(header.getAttribute("aria-expanded")).toBe("false");
      expect(root.querySelector(".tool-input-formatted")).toBeNull();

      renderQuestion(root, result);
      expect(header.getAttribute("aria-expanded")).toBe("true");
      expect(
        root.querySelector(".tool-input-formatted .ask-option-selected")
          ?.textContent,
      ).toContain("West");
    });

    it("lets a user read pending questions and keeps their selection across results", async () => {
      const root = roots.create();
      renderQuestion(root);
      const header = root.querySelector<HTMLElement>(".tool-header")!;
      await act(() => {
        header.click();
      });
      expect(header.getAttribute("aria-expanded")).toBe("true");
      expect(
        root.querySelector(".tool-input-formatted .ask-question-text")
          ?.textContent,
      ).toBe("Which region?");

      renderQuestion(root, result);
      expect(header.getAttribute("aria-expanded")).toBe("true");
      await act(() => {
        header.click();
      });
      renderQuestion(root, { ...result });
      expect(header.getAttribute("aria-expanded")).toBe("false");
      expect(root.querySelector(".tool-input-formatted")).toBeNull();
    });

    it("keeps a question closed on arrival if the user closed it while pending", async () => {
      const root = roots.create();
      renderQuestion(root);
      const header = root.querySelector<HTMLElement>(".tool-header")!;
      await act(() => {
        header.click();
      });
      await act(() => {
        header.click();
      });
      expect(header.getAttribute("aria-expanded")).toBe("false");

      renderQuestion(root, result);
      expect(header.getAttribute("aria-expanded")).toBe("false");
      expect(root.querySelector(".tool-input-formatted")).toBeNull();
    });
  });

  it("keeps Grep collapsed when all arguments appear in the title bar", () => {
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "Grep",
        driver: "claude",
        input: {
          pattern: "sample",
          path: "/src",
          output_mode: "content",
          "-i": true,
          "-n": true,
        },
      }),
      root,
    );
    const header = root.querySelector(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(
      Array.from(
        header.querySelectorAll(".tool-subtitle-tag"),
        (tag) => tag.textContent,
      ),
    ).toEqual(["content", "-i", "-n"]);
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it.each([
    { name: "Grep", input: { pattern: "sample", foo: 1 }, field: "foo" },
    {
      name: "WebSearch",
      input: { query: "sample", allowed_domains: ["example.com"] },
      field: "allowed_domains",
    },
    {
      name: "Read",
      input: { file_path: "/sample.pdf", pages: "2" },
      field: "pages",
    },
  ])("opens $name to show $field", ({ name, input, field }) => {
    const root = roots.create();
    roots.render(h(ToolCall, { name, driver: "claude", input }), root);
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    const body = root.querySelector<HTMLElement>(".tool-input-formatted")!;
    expect(fieldRows(body, field)).toHaveLength(1);
  });

  it("omits the explicit Agent background default from the input body", () => {
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "Agent",
        driver: "claude",
        input: { prompt: "First line\nSecond line", run_in_background: false },
      }),
      root,
    );
    const body = root.querySelector<HTMLElement>(".tool-input-formatted")!;
    expect(body.textContent).toContain("Second line");
    expect(fieldRows(body, "run_in_background")).toHaveLength(0);
  });

  it.each([
    { name: "Grep", text: '{"pattern":"x","path":"', open: false },
    { name: "Read", text: '{"file_path":"', open: false },
    { name: "Grep", text: '{"path":"/a"}', open: true },
  ])(
    "renders streamed $name input $text with expanded state $open",
    ({ name, text, open }) => {
      const root = roots.create();
      renderStream(root, name, text);
      expect(
        root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
      ).toBe(String(open));
      expect(root.querySelector(".tool-input-formatted") !== null).toBe(open);
    },
  );

  function renderStream(root: HTMLDivElement, name: string, text: string) {
    const input = toolInput({
      type: "tool_use",
      itemId: "1",
      creationOrder: 1,
      completed: false,
      name,
      driver: "claude",
      text,
    });
    roots.render(
      h(ToolCall, { name, driver: "claude", input, streaming: true }),
      root,
    );
  }

  it("keeps streamed Edit input open as its diff arrives", () => {
    const root = roots.create();
    renderStream(root, "Edit", '{"file_path":"/a"');
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    renderStream(
      root,
      "Edit",
      '{"file_path":"/a","old_string":"before","new_string":"after"}',
    );
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    expect(root.querySelector(".tool-input-formatted")?.textContent).toContain(
      "after",
    );
  });

  it("follows streamed Grep input until the user pins it", async () => {
    const root = roots.create();
    renderStream(root, "Grep", '{"path":"/a"');
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("true");

    renderStream(root, "Grep", '{"path":"/a","pattern":"x"}');
    expect(header.getAttribute("aria-expanded")).toBe("false");
    await act(() => {
      header.click();
    });
    renderStream(root, "Grep", '{"path":"/a","pattern":"xy"}');
    expect(header.getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it("toggles the input and result independently", async () => {
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "Read",
        driver: "claude",
        input: { file_path: "/sample.pdf", pages: "2" },
        result: makeResult({}, "sample output"),
      }),
      root,
    );
    const input = root.querySelector<HTMLElement>(".tool-header")!;
    const result = root.querySelector<HTMLElement>(".tool-result-header")!;
    expect(input.getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".tool-result-container")).toBeNull();
    await act(() => {
      result.click();
    });
    expect(result.textContent).toBe("Result");
    expect(result.querySelector(".disclosure-icon")?.innerHTML).toBe(
      disclosureOpen.trim(),
    );
    expect(root.querySelector(".tool-result-container")).not.toBeNull();
    expect(input.getAttribute("aria-expanded")).toBe("true");
    await act(() => {
      input.click();
    });
    expect(input.getAttribute("aria-expanded")).toBe("false");
    expect(root.querySelector(".tool-result-container")).not.toBeNull();
  });

  const expectedResults: [
    key: string,
    kind: ReturnType<typeof resolveResultKind>,
    visible: boolean,
    input?: Record<string, unknown>,
  ][] = [
    ["agy/ask_question", "confirmation", false],
    ["agy/define_subagent", "confirmation", false],
    ["agy/edit_file", "confirmation", false],
    ["agy/generate_image", "remote", true],
    ["agy/invoke_subagent", "agent", true],
    ["agy/manage_subagents", "query", true],
    ["agy/manage_task", "query", true, { Action: "list" }],
    ["agy/read_file", "local-read", false],
    ["agy/run_command", "command", true],
    ["agy/schedule", "confirmation", false],
    ["agy/search_web", "remote", true],
    ["agy/send_message", "confirmation", false],
    ["agy/update_steps", "confirmation", false],
    ["agy/write_file", "confirmation", false],
    ["claude/Agent", "agent", true],
    ["claude/AskUserQuestion", "folded", false],
    ["claude/Bash", "command", true],
    ["claude/CronCreate", "confirmation", false],
    ["claude/CronDelete", "confirmation", false],
    ["claude/CronList", "query", true],
    ["claude/Edit", "confirmation", false],
    ["claude/EnterPlanMode", "confirmation", false],
    ["claude/EnterWorktree", "confirmation", false],
    ["claude/ExitPlanMode", "confirmation", false],
    ["claude/ExitWorktree", "confirmation", false],
    ["claude/Glob", "local-read", false],
    ["claude/Grep", "local-read", false],
    ["claude/LSP", "local-read", false],
    ["claude/ListAgents", "query", true],
    ["claude/ListMcpResourcesTool", "remote", true],
    ["claude/Monitor", "confirmation", false],
    ["claude/NotebookEdit", "confirmation", false],
    ["claude/PowerShell", "command", true],
    ["claude/PushNotification", "confirmation", false],
    ["claude/Read", "local-read", false],
    ["claude/ReadMcpResourceDirTool", "remote", true],
    ["claude/ReadMcpResourceTool", "remote", true],
    ["claude/RemoteTrigger", "confirmation", false, { action: "run" }],
    ["claude/ReportFindings", "confirmation", false],
    ["claude/ScheduleWakeup", "confirmation", false],
    ["claude/SendMessage", "confirmation", false],
    ["claude/Skill", "confirmation", false],
    ["claude/Task", "agent", true],
    ["claude/TaskCreate", "confirmation", false],
    ["claude/TaskGet", "query", true],
    ["claude/TaskList", "query", true],
    ["claude/TaskOutput", "command", true],
    ["claude/TaskStop", "confirmation", false],
    ["claude/TaskUpdate", "confirmation", false],
    ["claude/TeamCreate", "confirmation", false],
    ["claude/TeamDelete", "confirmation", false],
    ["claude/TodoWrite", "confirmation", false],
    ["claude/ToolSearch", "local-read", false],
    ["claude/WebFetch", "remote", true],
    ["claude/WebSearch", "remote", true],
    ["claude/Workflow", undefined, true],
    ["claude/Write", "confirmation", false],
    ["codex/apply_patch", "confirmation", false],
    ["codex/closeAgent", undefined, true],
    ["codex/commandExecution", "command", true],
    ["codex/exec", "command", true],
    ["codex/exec_command", "command", true],
    ["codex/fileChange", "confirmation", false],
    ["codex/followupTask", undefined, true],
    ["codex/interruptAgent", undefined, true],
    ["codex/listAgents", "query", true],
    ["codex/local_shell_call", "command", true],
    ["codex/resumeAgent", undefined, true],
    ["codex/sendInput", undefined, true],
    ["codex/sendMessage", undefined, true],
    ["codex/spawnAgent", undefined, true],
    ["codex/subAgentActivity", "confirmation", false],
    ["codex/wait", "command", true],
    ["codex/webSearch", "remote", true],
    ["copilot/apply_patch", "confirmation", false],
    ["copilot/ask_user", "query", true],
    ["copilot/bash", "command", true],
    ["copilot/context_board", "query", true, { command: "get_board" }],
    ["copilot/create", "confirmation", false],
    ["copilot/dynamic_workflows_manage", "query", true],
    ["copilot/edit", "confirmation", false],
    ["copilot/exit_plan_mode", "confirmation", false],
    ["copilot/fetch_copilot_cli_documentation", "remote", true],
    ["copilot/generic_tool_search", "local-read", false],
    ["copilot/glob", "local-read", false],
    ["copilot/grep", "local-read", false],
    ["copilot/lexical_code_search", "remote", true],
    ["copilot/list_agents", "query", true],
    ["copilot/list_bash", "query", true],
    ["copilot/manage_schedule", "query", true, { action: "list" }],
    ["copilot/read_agent", "agent", true],
    ["copilot/read_bash", "command", true],
    ["copilot/read_inbox", "agent", true],
    ["copilot/report_intent", "confirmation", false],
    ["copilot/run_dynamic_workflow", "confirmation", false],
    ["copilot/semantic_code_search", "remote", true],
    ["copilot/send_inbox", "confirmation", false],
    ["copilot/skill", "confirmation", false],
    ["copilot/sql", "query", true],
    ["copilot/stop_bash", "confirmation", false],
    [
      "copilot/str_replace_editor",
      "local-read",
      false,
      { command: "view", path: "/sample.txt" },
    ],
    ["copilot/task", "agent", true],
    ["copilot/task_complete", "confirmation", false],
    ["copilot/tool_search_tool", "local-read", false],
    ["copilot/update_todo", "confirmation", false],
    ["copilot/view", "local-read", false],
    ["copilot/web_fetch", "remote", true],
    ["copilot/write_agent", "confirmation", false],
    ["cydo:Answer", "agent", true],
    ["cydo:Ask", "agent", true],
    ["cydo:AskUserQuestion", "folded", false],
    ["cydo:Bash", "command", true],
    ["cydo:CreateTask", "confirmation", false],
    ["cydo:CreateWorktree", "confirmation", false],
    ["cydo:Handoff", "confirmation", false],
    ["cydo:Request", "agent", true],
    ["cydo:SwitchMode", "confirmation", false],
    ["cydo:Task", "agent", true],
    ["cydo:UnsandboxedCommand", "command", true],
    ["cydo:WaitUntil", undefined, true],
    ["opencode/shell", "command", true],
    ["opencode/subagent", "agent", true],
    ["opencode/edit", "confirmation", false],
    ["opencode/execute", "command", true],
    ["opencode/glob", "local-read", false],
    ["opencode/grep", "local-read", false],
    ["opencode/patch", "confirmation", false],
    ["opencode/read", "local-read", false],
    ["opencode/skill", "local-read", false],
    ["opencode/todowrite", "confirmation", false],
    ["opencode/webfetch", "remote", true],
    ["opencode/websearch", "remote", true],
    ["opencode/write", "confirmation", false],
    ["pi/bash", "command", true],
    ["pi/edit", "confirmation", false],
    ["pi/find", "local-read", false],
    ["pi/grep", "local-read", false],
    ["pi/ls", "local-read", false],
    ["pi/powershell", "command", true],
    ["pi/read", "local-read", false],
    ["pi/write", "confirmation", false],
  ];

  function resultFixture(
    key: string,
    input?: Record<string, unknown>,
  ): ToolInputFixture {
    const [namespace, name] = key.split(/[/:]/);
    const fixture = toolInputFixtures[key] ?? {
      name: name!,
      ...(key.includes(":")
        ? { toolServer: namespace }
        : { driver: namespace }),
      sample: {},
    };
    return { ...fixture, sample: input ?? fixture.sample };
  }

  function renderResult(
    { name, driver, toolServer, sample }: ToolInputFixture,
    result = makeResult({}, "ok"),
  ): HTMLDivElement {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, { name, driver, toolServer, input: sample, result }),
      ),
    );
    expect(root.querySelector(".tool-result-header")).not.toBeNull();
    return root;
  }

  function resultDefault(
    { name, driver, toolServer, sample }: ToolInputFixture,
    result: ToolResult,
    shell: Parameters<typeof toolResultDefaultOpen>[0]["shell"] = null,
  ): boolean {
    return toolResultDefaultOpen({
      name,
      driver,
      toolServer,
      input: sample,
      result,
      shell,
    });
  }

  function expectResultDefault(
    key: string,
    kind: ReturnType<typeof resolveResultKind>,
    visible: boolean,
    input?: Record<string, unknown>,
  ) {
    const fixture = resultFixture(key, input);
    const result = makeResult({}, "ok");
    expect(resolveResultKind(toolViews[key], fixture.sample, result)).toBe(
      kind,
    );
    const renderedOpen =
      renderResult(fixture, result).querySelector(".tool-result-container") !==
      null;
    expect(renderedOpen).toBe(visible);
    expect(resultDefault(fixture, result)).toBe(renderedOpen);
  }

  const childThreadId = "sample-child-thread";
  const childReply = "**Child reply**";

  function collaborationResult(status: string, message: string | null) {
    return {
      agentsStates: {
        [childThreadId]: message === null ? { status } : { status, message },
      },
    };
  }

  it.each([
    [
      "completed reply",
      collaborationResult("completed", childReply),
      "agent",
      [{ threadId: childThreadId, status: "completed", message: childReply }],
    ],
    [
      "child error",
      collaborationResult("errored", "Usage limit reached"),
      "agent",
      [
        {
          threadId: childThreadId,
          status: "errored",
          message: "Usage limit reached",
        },
      ],
    ],
    [
      "all messages absent",
      {
        agentsStates: {
          [childThreadId]: { status: "running" },
          second: { status: "pendingInit" },
        },
        extra: true,
      },
      "confirmation",
      [
        { threadId: childThreadId, status: "running", message: null },
        { threadId: "second", status: "pendingInit", message: null },
      ],
      { extra: true },
    ],
    ["an empty map", { agentsStates: {} }, "confirmation", []],
    [
      "a malformed state",
      { agentsStates: { [childThreadId]: { status: "running", message: 42 } } },
      undefined,
      undefined,
    ],
    [
      "a null wire message",
      {
        agentsStates: { [childThreadId]: { status: "running", message: null } },
      },
      undefined,
      undefined,
    ],
    ["a missing map", undefined, undefined, undefined],
  ] as const)(
    "decodes and classifies Codex collaboration results with %s",
    (_, toolResult, kind, agents, rest: Record<string, unknown> = {}) => {
      expect(decodeAgentsStates(toolResult)).toEqual(
        agents === undefined ? undefined : { agents, rest },
      );
      expect(
        codexAgentStatesKind({ input: {}, result: makeResult({ toolResult }) }),
      ).toBe(kind);
    },
  );

  it.each([
    ["codex/spawnAgent", "pendingInit"],
    ["codex/sendInput", "running"],
    ["codex/resumeAgent", "running"],
    ["codex/closeAgent", "shutdown"],
    ["codex/wait", "running"],
    ["codex/sendMessage", "running"],
    ["codex/followupTask", "running"],
    ["codex/interruptAgent", "interrupted"],
  ])(
    "%s opens collaboration results only when a child has a message",
    (key, status) => {
      const fixture = resultFixture(key, {
        receiverThreadIds: [childThreadId],
      });
      const acknowledgement = makeResult(
        { toolResult: collaborationResult(status, null) },
        "Collaboration status",
      );
      expect(
        resolveResultKind(toolViews[key], fixture.sample, acknowledgement),
      ).toBe("confirmation");
      expect(
        renderResult(fixture, acknowledgement).querySelector(
          ".tool-result-container",
        ),
      ).toBeNull();

      const toolResult = collaborationResult("completed", childReply);
      const reply = makeResult({ toolResult });
      expect(resolveResultKind(toolViews[key], fixture.sample, reply)).toBe(
        "agent",
      );
      expect(
        renderResult(fixture, reply).querySelector(
          ".tool-result-container strong",
        )?.textContent,
      ).toBe("Child reply");
      expect(
        unknownToolResultFields(fixture.name, undefined, "codex", toolResult),
      ).toEqual({});
    },
  );

  it("links a completed Codex child result to the virtual task", () => {
    const owner = makeTaskState(101);
    const child = {
      ...makeTaskState(102, false, false, "Child task"),
      parentTid: 101,
      resourceKind: "codex_thread" as const,
      resourceId: childThreadId,
    };
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, {
          name: "wait",
          driver: "codex",
          input: { receiverThreadIds: [childThreadId] },
          taskTid: 101,
          result: makeResult({
            toolResult: collaborationResult("completed", childReply),
          }),
        }),
        {
          tasks: new Map([
            [owner.uuid, owner],
            [child.uuid, child],
          ]),
        },
      ),
    );
    const result = root.querySelector(".tool-result-container");
    expect(result?.textContent).toContain("Task result from");
    const link = result?.querySelector(
      '[data-testid="codex-child-result-open"]',
    );
    expect(link?.getAttribute("href")).toBe("/task/102");
    expect(link?.textContent).toContain("Child task");
  });

  it("shows a Codex child error under the unresolved thread ID", () => {
    const root = renderResult(
      resultFixture("codex/wait", { receiverThreadIds: [childThreadId] }),
      makeResult({
        toolResult: collaborationResult("errored", "**Usage limit reached**"),
      }),
    );
    const result = root.querySelector(".tool-result-container");
    expect(result?.textContent).toContain("Error from");
    expect(result?.querySelector("code")?.textContent).toBe(childThreadId);
    expect(result?.querySelector("strong")?.textContent).toBe(
      "Usage limit reached",
    );
    expect(
      result?.querySelector('[data-testid="codex-child-result-open"]'),
    ).toBeNull();
  });

  it("opens a failed Codex close even when the child has no reply", () => {
    const fixture = resultFixture("codex/closeAgent", {
      receiverThreadIds: [childThreadId],
    });
    const result = makeResult({
      isError: true,
      toolResult: collaborationResult("shutdown", null),
    });
    expect(
      resolveResultKind(toolViews["codex/closeAgent"], fixture.sample, result),
    ).toBe("confirmation");
    expect(
      renderResult(fixture, result).querySelector(".tool-result-container"),
    ).not.toBeNull();
  });

  it.each([
    [{ status: "armed", message: "Waiting" }, "confirmation", false],
    [undefined, undefined, true],
    [{ status: "unrecognized" }, undefined, true],
  ] as const)(
    "classifies WaitUntil metadata %j as %s (visible: %s)",
    (toolResult, kind, visible) => {
      const fixture = resultFixture("cydo:WaitUntil");
      const result = makeResult({ toolResult }, "Waiting");
      expect(resultDefault(fixture, result)).toBe(visible);
      expect(
        resolveResultKind(toolViews["cydo:WaitUntil"], fixture.sample, result),
      ).toBe(kind);
      expect(
        renderResult(fixture, result).querySelector(
          ".tool-result-container",
        ) !== null,
      ).toBe(visible);
    },
  );

  it.each([
    [{ status: "async_launched" }, "confirmation", false],
    [{ status: "completed" }, "agent", true],
    [{ status: 1 }, undefined, true],
  ] as const)(
    "classifies Workflow's result %j as %s (visible: %s)",
    (toolResult, kind, visible) => {
      const fixture = resultFixture("claude/Workflow");
      const result = makeResult({ toolResult }, "workflow output");
      expect(
        resolveResultKind(toolViews["claude/Workflow"], fixture.sample, result),
      ).toBe(kind);
      expect(
        renderResult(fixture, result).querySelector(
          ".tool-result-container",
        ) !== null,
      ).toBe(visible);
    },
  );

  it.each([
    ["claude", "CronList", { jobs: [] }],
    [
      "claude",
      "ListAgents",
      { listing: "No reachable agents", sections: [], notes: [] },
    ],
    [
      "claude",
      "ReadMcpResourceTool",
      { contents: [{ text: "Sample note text" }] },
    ],
    ["copilot", "read_bash", { shellId: "c8-audit" }],
  ] as const)(
    "recognizes %s/%s metadata already shown as text",
    (driver, name, fields) => {
      expect(
        unknownToolResultFields(name, undefined, driver, {
          ...fields,
          unexpectedField: true,
        }),
      ).toEqual({ unexpectedField: true });
    },
  );

  it("shows OpenCode grep filters in a collapsed subtitle", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      h(ToolCall, {
        name: "grep",
        driver: "opencode",
        input: {
          pattern: "sample",
          include: "*.ts",
          literal: true,
          caseSensitive: false,
          limit: 20,
        },
      }),
    );
    const header = root.querySelector(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(
      Array.from(
        header.querySelectorAll(".tool-subtitle-tag"),
        (tag) => tag.textContent,
      ),
    ).toEqual(["include *.ts", "literal", "-i", "limit 20"]);
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  describe.each(["claude/WebFetch", "opencode/webfetch"])("%s links", (key) => {
    it.each([
      [
        "https:example.com/docs",
        "https://example.com/docs",
        "https://example.com/next",
      ],
      [
        "https://EXAMPLE.com/docs/page",
        "https://example.com/docs/page",
        "https://example.com/docs/next",
      ],
    ])(
      "keeps the original %s while linking to the absolute URL",
      (url, href, relativeLink) => {
        const root = renderResult(
          resultFixture(key, { url, prompt: "**Find the heading**" }),
          makeResult({}, "[Next page](next)"),
        );
        const link = root.querySelector<HTMLAnchorElement>("a.tool-subtitle");
        expect(link?.textContent).toBe(url);
        expect(link?.href).toBe(href);
        expect(link?.getAttribute("href")).toBe(href);
        expect(
          root.querySelector(".tool-input-formatted strong")?.textContent,
        ).toBe("Find the heading");
        expect(
          root.querySelector(".tool-result-container a")?.getAttribute("href"),
        ).toBe(relativeLink);
      },
    );

    it.each(["https://%", "file:///x", "mailto:a@b"])(
      "shows %s as plain text and keeps the Markdown prompt on error",
      (url) => {
        const root = renderResult(
          resultFixture(key, { url, prompt: "**Find the heading**" }),
          makeResult({ isError: true }, "Invalid URL"),
        );
        const subtitle = root.querySelector(".tool-subtitle");
        expect(subtitle?.textContent).toBe(url);
        expect(root.querySelector("a.tool-subtitle")).toBeNull();
        expect(
          root.querySelector(".tool-input-formatted strong")?.textContent,
        ).toBe("Find the heading");
        expect(
          root.querySelector(".tool-result-container")?.textContent,
        ).toContain("Invalid URL");
      },
    );
  });

  it.each(["text", "html"])(
    "shows OpenCode fetch format %s and timeout in the subtitle",
    (format) => {
      const root = renderResult(
        resultFixture("opencode/webfetch", {
          url: "https://example.com/docs/page",
          format,
          timeout: 15,
        }),
        makeResult({}, "[Raw content](next)"),
      );
      const header = root.querySelector(".tool-header")!;
      expect(header.getAttribute("aria-expanded")).toBe("false");
      expect(
        Array.from(
          header.querySelectorAll(".tool-subtitle-tag"),
          (tag) => tag.textContent,
        ),
      ).toEqual([format, "15s"]);
      const result = root.querySelector(".tool-result-container")!;
      expect(result.textContent).toContain("[Raw content](next)");
      expect(result.querySelector("a")).toBeNull();
    },
  );

  it("keeps OpenCode glob options in the collapsed subtitle", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      h(ToolCall, {
        name: "glob",
        driver: "opencode",
        input: { pattern: "*.ts", path: "src", hidden: true, limit: 15 },
      }),
    );
    const header = root.querySelector(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(
      Array.from(
        header.querySelectorAll(".tool-subtitle-tag"),
        (tag) => tag.textContent,
      ),
    ).toEqual(["hidden", "limit 15"]);
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it("renders native OpenCode search results as linked hits", () => {
    const root = renderResult(
      resultFixture("opencode/websearch"),
      makeResult({}, "1. [Search hit](https://example.com/hit)"),
    );
    const hit = root.querySelector(".tool-result-container a");
    expect(hit?.textContent).toBe("Search hit");
    expect(hit?.getAttribute("href")).toBe("https://example.com/hit");
  });

  it("specifies the result default for every registered tool", () => {
    expect(expectedResults.map(([key]) => key).sort()).toEqual(
      Object.keys(toolViews).sort(),
    );
  });

  it.each(expectedResults)(
    "%s declares %s with result visible by default: %s",
    expectResultDefault,
  );

  it.each<(typeof expectedResults)[number]>([
    ["agy/manage_task", "query", true, { Action: "status" }],
    ["agy/manage_task", "confirmation", false, { Action: "kill" }],
    ["agy/manage_subagents", "confirmation", false, { Action: "kill" }],
    ["claude/RemoteTrigger", "query", true, { action: "list" }],
    ["claude/RemoteTrigger", "query", true, { action: "get" }],
    ["claude/RemoteTrigger", "query", true, { action: "list_runs" }],
    ["claude/RemoteTrigger", "query", true, { action: "get_run_log" }],
    ["copilot/manage_schedule", "confirmation", false, { action: "stop" }],
    ["copilot/context_board", "query", true, { command: "get" }],
    ["copilot/context_board", "confirmation", false, { command: "add" }],
    [
      "copilot/str_replace_editor",
      "confirmation",
      false,
      { command: "create", path: "/sample.txt", file_text: "new" },
    ],
    [
      "copilot/str_replace_editor",
      "confirmation",
      false,
      {
        command: "str_replace",
        path: "/sample.txt",
        old_str: "old",
        new_str: "new",
      },
    ],
    [
      "copilot/str_replace_editor",
      "confirmation",
      false,
      {
        command: "insert",
        path: "/sample.txt",
        insert_line: 1,
        new_str: "new",
      },
    ],
    ["agy/manage_task", undefined, true, {}],
    ["agy/manage_subagents", undefined, true, { Action: false }],
    ["claude/RemoteTrigger", undefined, true, {}],
    ["copilot/manage_schedule", undefined, true, { action: false }],
    ["copilot/context_board", undefined, true, {}],
    [
      "copilot/str_replace_editor",
      undefined,
      true,
      { command: "unrecognized", path: "/sample.txt" },
    ],
  ])(
    "%s declares %s with result visible by default: %s for %j",
    expectResultDefault,
  );

  it.each([
    { name: "search_fetch", toolServer: "kagi", sample: { query: "x" } },
    { name: "Unregistered", driver: "claude", sample: { query: "x" } },
  ])("$name shows unregistered input and result by default", (fixture) => {
    const root = renderResult(fixture);
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    const input = root.querySelector<HTMLElement>(".tool-input-formatted")!;
    expect(fieldRows(input, "query")).toHaveLength(1);
    expect(input.textContent).toContain("x");
    expect(root.querySelector(".tool-result-container")?.textContent).toContain(
      "ok",
    );
  });

  it("shows a structured third-party Claude MCP result without diagnostics", () => {
    const structuredContent = {
      note: "C8 local MCP structured note",
      count: 1,
    };
    const text = JSON.stringify(structuredContent);
    const root = renderResult(
      { ...resultFixture("c8fixture:structured_note", {}), driver: "claude" },
      makeResult({ toolResult: { content: text, structuredContent } }, [
        { type: "text", text },
      ]),
    );
    expect(root.querySelector(".tool-result-container")?.textContent).toContain(
      text,
    );
    expect(root.querySelector(".unknown-result-fields")).toBeNull();
  });

  it("shows a Claude MCP text result without treating metadata as an unknown field", () => {
    const content = [{ type: "text", text: "C8 local MCP metadata note" }];
    const root = renderResult(
      {
        ...resultFixture("c8fixture:metadata_note", {}),
        driver: "claude",
      },
      makeResult(
        {
          toolResult: {
            content,
            _meta: { "c8fixture/test": "metadata-only marker" },
          },
        },
        content,
      ),
    );
    expect(root.querySelector(".tool-result-container")?.textContent).toContain(
      "C8 local MCP metadata note",
    );
    expect(root.querySelector(".unknown-result-fields")).toBeNull();
  });

  it.each<[string, ToolResult["content"]]>([
    ["kagi:search_fetch", ""],
    ["claude/CronList", ""],
    ["claude/WebSearch", "Links: []"],
    ["kagi:search_fetch", [{ type: "text", text: "" }]],
    ["kagi:search_fetch", " \t \n "],
    ["kagi:search_fetch", [{ type: "text", text: " \t \n " }]],
  ])("%s omits the result drawer for an empty success", (key, content) => {
    const { name, driver, toolServer, sample } = resultFixture(key, {});
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, {
          name,
          driver,
          toolServer,
          input: sample,
          result: makeResult({ isError: false }, content),
        }),
      ),
    );
    expect(root.querySelector(".tool-call")).not.toBeNull();
    expect(
      root.querySelector(
        '[data-testid="tool-result"], .tool-result-header, .tool-result-container',
      ),
    ).toBeNull();
  });

  it("omits the drawer when Claude Bash completes without output", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, {
          name: "Bash",
          driver: "claude",
          input: { command: "true" },
          result: makeResult(
            { toolResult: { stdout: "", stderr: "", interrupted: false } },
            [{ type: "text", text: "(Bash completed with no output)" }],
          ),
        }),
      ),
    );
    expect(root.querySelector(".tool-call")).not.toBeNull();
    expect(root.querySelector(".tool-result-header")).toBeNull();
    expect(root.querySelector(".tool-result-container")).toBeNull();
  });

  it.each(["claude/Read", "cydo:CreateTask"])(
    "%s opens a failed result even when success is collapsed",
    (key) => {
      const root = renderResult(
        resultFixture(key),
        makeResult({ isError: true }, "tool failed"),
      );
      expect(
        root.querySelector(".tool-result-container")?.textContent,
      ).toContain("tool failed");
    },
  );

  it("opens an Edit error by default", () => {
    expect(
      resultDefault(
        resultFixture("claude/Edit"),
        makeResult({ isError: true }, "Edit failed"),
      ),
    ).toBe(true);
  });

  it.each([
    ["diff output", { output: "diff", write: false }, false],
    ["git object output", { output: "git-object", write: false }, false],
    ["a write", { write: true }, false],
    ["plan output", { output: "plan", write: false }, true],
  ] as const)("sets the Bash result default for %s", (_, shell, open) => {
    expect(
      resultDefault(resultFixture("claude/Bash"), makeResult({}, "ok"), shell),
    ).toBe(open);
  });

  it("opens a Bash background notice even for a write", () => {
    const result = makeResult(
      { toolResult: { stdout: "", backgroundTaskId: "task-1" } },
      "Running in the background",
    );
    expect(
      resultDefault(resultFixture("claude/Bash"), result, { write: true }),
    ).toBe(true);
  });

  const readOnly = makeResult(
    {
      toolResult: {
        commandActions: [
          { type: "read" },
          { type: "listFiles" },
          { type: "search" },
        ],
      },
    },
    "ok",
  );
  const mixed = makeResult({
    toolResult: { commandActions: [{ type: "read" }, { type: "unknown" }] },
  });

  const declared = resolveResultKind(
    toolViews["agy/manage_task"],
    { Action: "list" },
    readOnly,
  );

  it.each(["codex/commandExecution", "claude/Bash"])(
    "%s collapses a result with read-only command actions",
    (key) => {
      const fixture = resultFixture(key);
      expect(resultDefault(fixture, readOnly)).toBe(false);
      const root = renderResult(fixture, readOnly);
      expect(root.querySelector(".tool-result-container")).toBeNull();
    },
  );

  it.each(["codex", "copilot"])(
    "%s keeps third-party MCP results with server-owned commandActions open",
    (driver) => {
      const fixture = {
        ...resultFixture("fixture:collision_note", {}),
        driver,
      };
      expect(resultDefault(fixture, readOnly)).toBe(true);
      const root = renderResult(fixture, readOnly);
      expect(root.querySelector(".tool-result-container")).not.toBeNull();
      expect(
        root.querySelector(".tool-result-container")?.textContent,
      ).toContain("ok");
    },
  );

  it.each<{
    label: string;
    args: Parameters<typeof operationResultKind>;
    expected: ReturnType<typeof operationResultKind>;
  }>([
    {
      label: "ordinary result",
      args: ["remote", null, false, undefined],
      expected: "remote",
    },
    {
      label: "background notice",
      args: ["command", { output: "diff", write: true }, true, undefined],
      expected: "command",
    },
    {
      label: "semantic plan wins over read-only actions",
      args: ["confirmation", { output: "plan", write: false }, false, readOnly],
      expected: "command",
    },
    {
      label: "semantic Git object",
      args: [
        "command",
        { output: "git-object", write: false },
        false,
        undefined,
      ],
      expected: "local-read",
    },
    {
      label: "semantic diff",
      args: ["command", { output: "diff", write: false }, false, undefined],
      expected: "local-read",
    },
    {
      label: "semantic write",
      args: ["command", { write: true }, false, undefined],
      expected: "confirmation",
    },
    {
      label: "read-only command actions",
      args: ["command", null, false, readOnly],
      expected: "local-read",
    },
    {
      label: "mixed actions",
      args: ["command", null, false, mixed],
      expected: "command",
    },
    {
      label: "function kind without reclassification",
      args: [declared, null, false, undefined],
      expected: "query",
    },
    {
      label: "function kind with reclassification",
      args: [declared, null, false, readOnly],
      expected: "local-read",
    },
    {
      label: "unknown tool",
      args: [
        resolveResultKind(undefined, {}, readOnly),
        null,
        false,
        undefined,
      ],
      expected: undefined,
    },
    {
      label: "undecodable function kind",
      args: [
        resolveResultKind(toolViews["agy/manage_task"], {}, readOnly),
        null,
        false,
        undefined,
      ],
      expected: undefined,
    },
  ])("classifies $label", ({ args, expected }) => {
    expect(operationResultKind(...args)).toBe(expected);
  });
});

describe("tool input views", () => {
  const roots = ownedRoots();

  function renderInput(
    root: HTMLDivElement,
    fixture: ToolInputFixture,
    input = fixture.sample,
    toolServer = fixture.toolServer,
  ) {
    const view = toolInputView(
      fixture.name,
      toolServer,
      fixture.driver,
      input,
      fixture.ctx ?? { streaming: fixture.name === "AskUserQuestion" },
    );
    roots.render(
      withTaskLinks(
        h(
          HighlightGateContext.Provider,
          { value: false },
          view.subtitle,
          view.body,
        ),
      ),
      root,
    );
    return view;
  }

  function expectSpecialized(
    root: HTMLElement,
    sample: Record<string, unknown>,
    remainder: readonly string[] = [],
    specializedLabels: readonly string[] = [],
  ) {
    for (const key of Object.keys(sample)) {
      const rows = fieldRows(root, key);
      const specialized = specializedLabels.includes(key);
      expect(rows).toHaveLength(specialized || remainder.includes(key) ? 1 : 0);
      if (specialized) {
        expect(
          rows[0]?.querySelector(":scope > .field-value")?.textContent,
        ).toBe(sample[key]);
      }
    }
  }

  it("has a fixture for every registered input view", () => {
    expect(Object.keys(toolInputFixtures).sort()).toEqual(
      Object.keys(toolViews)
        .filter((key) => toolViews[key]!.input !== undefined)
        .sort(),
    );
  });

  it("shows the Pi read path in the subtitle", () => {
    const root = roots.create();
    const path = "/repo/docs/notes.txt";
    renderInput(root, { name: "read", driver: "pi", sample: { path } });
    expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(path);
  });

  it.each(["claude/Bash", "cydo:Bash", "cydo:UnsandboxedCommand"])(
    "%s renders the command unlabeled",
    (key) => {
      const fixture = toolInputFixtures[key]!;
      const root = roots.create();
      renderInput(root, fixture);
      expect(fieldLabels(root)).toEqual(
        (fixture.remainder ?? []).map((field) => field + ":"),
      );
    },
  );

  function showsDerived(
    root: HTMLElement,
    rendering: ReturnType<NonNullable<ToolInputFixture["derived"]>[string]>,
  ): boolean {
    return (
      rendering !== undefined &&
      (rendering.absent === undefined ||
        root.querySelector(rendering.absent) === null) &&
      (rendering.selector === undefined ||
        Array.from(root.querySelectorAll(rendering.selector)).some(
          (element) =>
            rendering.text === undefined ||
            element.textContent === rendering.text,
        ))
    );
  }

  describe.each(Object.entries(toolInputFixtures))("%s", (_key, fixture) => {
    const { sample, nested = [], derived = {} } = fixture;
    const leaves = inputLeaves(sample);

    beforeEach(async () => {
      const command = sample.command;
      if (typeof command === "string")
        await act(async () => {
          await analyzeEmbedded(toolProgram("bash"), command);
        });
    });

    it("shows the sample in the specialized view", async () => {
      const root = roots.create();
      renderInput(root, fixture);
      expectSpecialized(
        root,
        sample,
        fixture.remainder,
        fixture.specializedLabels,
      );
      for (const [path, value] of leaves) {
        const expectation = derived[path.join(".")];
        if (expectation) {
          const rendering = expectation(value);
          expect(showsDerived(root, rendering), path.join(".")).toBe(true);
          expect(fieldRows(root, path.at(-1)!), path.join(".")).toHaveLength(0);
        }
      }
      const visible = leaves.filter(
        ([path, value]) =>
          !derived[path.join(".")] &&
          (typeof value === "string" || typeof value === "number"),
      );
      await actPoll({
        description: "sample values in the tool input",
        ready: () =>
          visible.every(([, value]) =>
            root.textContent.includes(String(value)),
          ),
      });
      for (const [path, value] of visible) {
        expect(root.textContent, path.join(".")).toContain(String(value));
      }
    });

    it("shows an unknown field without falling back", () => {
      const root = roots.create();
      renderInput(root, fixture, { ...sample, zz_unknown: "zz-sentinel" });
      expectSpecialized(
        root,
        sample,
        fixture.remainder,
        fixture.specializedLabels,
      );
      expect(
        fieldRows(root, "zz_unknown").map((row) => row.textContent),
      ).toEqual(["zz_unknown: zz-sentinel"]);
    });

    for (const path of nested) {
      it(`shows an unknown field inside ${path}`, () => {
        const input = structuredClone(sample);
        inputObject(input, path.split(".")).zz_nested = "zz-nested-sentinel";
        const root = roots.create();
        renderInput(root, fixture, input);
        const nesting: Record<string, string> = {
          "changes.0": ".filechange-change",
          "changes.0.kind":
            ".filechange-change .tool-input-field:has(> .field-label)",
          "edits.0": ".pi-edit",
          "todos.0": ".todo-list > div:has(> .todo-item)",
          "steps.0": ".todo-list > div:has(> .todo-item)",
          "questions.0": ".ask-question",
          "questions.0.options.0": ".ask-question .ask-option",
          "tasks.0": ".cydo-task-spec",
        };
        const row = fieldRows(root, "zz_nested")[0];
        expect(row?.textContent).toBe("zz_nested: zz-nested-sentinel");
        expect(row?.closest(nesting[path]!)).not.toBeNull();
        if (path === "changes.0.kind") {
          expect(fieldRows(root, "kind")).toHaveLength(1);
          expect(fieldRows(root, "kind")[0]?.contains(row!)).toBe(true);
        }
      });
    }

    for (const [path, original] of leaves) {
      const dottedPath = path.join(".");
      const ownerPath = path.slice(0, -1);
      const key = path.at(-1)!;
      it(`preserves unexpected values at ${dottedPath}`, async () => {
        const root = roots.create();
        for (const value of [null, "", " \t  ", 0, true, {}, [], "zz-other"]) {
          if (JSON.stringify(value) === JSON.stringify(original)) continue;
          const input = structuredClone(sample);
          inputObject(input, ownerPath)[key] = value;
          if (
            ownerPath.length === 0 &&
            key === "command" &&
            typeof value === "string"
          ) {
            // The raw fallback can already show the text before parsing
            // completes. Populate the cache before rendering that command.
            await act(async () => {
              await analyzeEmbedded(toolProgram("bash"), value);
            });
          }
          const rejectsCompletedAsk =
            fixture.name === "AskUserQuestion" &&
            (dottedPath === "questions.0.question" ||
              dottedPath === "questions.0.options.0.label") &&
            typeof value !== "string";
          renderInput(
            root,
            rejectsCompletedAsk
              ? { ...fixture, ctx: { streaming: false } }
              : fixture,
            input,
          );
          const hasRemainder = () =>
            fieldRows(root, key).length > 0 ||
            ownerPath.some((ancestor, index) =>
              fieldRows(root, ancestor).some((row) => {
                const block = row.querySelector(".field-value-block");
                if (!block) return false;
                const displayed: unknown = JSON.parse(block.textContent);
                const leaf = path
                  .slice(index + 1)
                  .reduce<unknown>(
                    (parent, segment) =>
                      parent !== null && typeof parent === "object"
                        ? (parent as Record<string, unknown>)[segment]
                        : undefined,
                    displayed,
                  );
                return JSON.stringify(leaf) === JSON.stringify(value);
              }),
            );
          if (value === "" && fixture.emptyDefaults?.includes(dottedPath)) {
            expect(hasRemainder(), dottedPath).toBe(false);
            continue;
          }
          const expectation = derived[dottedPath];
          const derivedRendering = expectation?.(value);
          const visible = () =>
            expectation
              ? derivedRendering === undefined
                ? hasRemainder()
                : showsDerived(root, derivedRendering) && !hasRemainder()
              : hasRemainder() ||
                ((typeof value === "number" ||
                  (typeof value === "string" && value !== "")) &&
                  root.textContent.includes(String(value)));
          if (
            !visible() &&
            expectation === undefined &&
            (typeof value === "number" ||
              (typeof value === "string" && value !== ""))
          ) {
            await actPoll({
              description: `${dottedPath} = ${JSON.stringify(value)} in the tool input`,
              ready: visible,
            });
          }
          expect(
            visible(),
            `${dottedPath} = ${JSON.stringify(value)} rendered as ${root.textContent}`,
          ).toBe(true);
        }
      });
    }

    it("renders an MCP tool with the same name generically", () => {
      const root = roots.create();
      const view = renderInput(root, fixture, sample, "example");
      expect(view.subtitle).toBeNull();
      expect(fieldLabels(root)).toEqual(
        Object.keys(sample).map((key) => key + ":"),
      );
    });
  });

  it.each([
    {
      tool: "claude/Read",
      input: { file_path: "", offset: 5 },
      fields: ['file_path: ""', "offset: 5"],
    },
    {
      tool: "claude/Grep",
      input: { pattern: "p", glob: "" },
      fields: ['glob: ""'],
    },
    {
      tool: "claude/Task",
      input: { prompt: "x", subagent_type: "" },
      fields: ['subagent_type: ""'],
    },
    {
      tool: "claude/SendMessage",
      input: { type: "message", recipient: "" },
      fields: ['recipient: ""'],
    },
    {
      tool: "codex/fileChange",
      input: {
        changes: [
          { path: "/a", kind: { type: "add" }, diff: "x", old_string: "y" },
        ],
      },
      fields: ["old_string: y"],
    },
    {
      tool: "claude/Edit",
      input: { file_path: "/f", old_string: null, new_string: "t" },
      fields: ["file_path: /f", "old_string: null", "new_string: t"],
    },
  ])(
    "keeps rejected or unhandled $tool fields visible ($fields)",
    ({ tool, input, fields }) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures[tool]!, input);
      const rows = Array.from(
        root.querySelectorAll(".field-label"),
        (label) => label.parentElement!.textContent,
      );
      expect(rows).toEqual(fields);
    },
  );

  it("distinguishes a limit-only Read from a Read with an explicit offset", () => {
    const root = roots.create();
    const fixture = toolInputFixtures["claude/Read"]!;
    const input = { file_path: "/sample/read.txt", limit: 5 };
    renderInput(root, fixture, input);
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
      "(first 5 lines)",
    );
    expectSpecialized(root, input);
    renderInput(root, fixture, { ...input, offset: 1 });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe("(1–5)");
    expectSpecialized(root, { ...input, offset: 1 });
  });

  it.each([
    {
      tool: "claude/Grep",
      input: {
        pattern: "needle",
        path: "/src",
        output_mode: "content",
        "-i": true,
        "-n": true,
        "-A": 1,
        "-B": 2,
        "-C": 3,
        type: "ts",
        head_limit: 12,
        offset: 4,
        multiline: true,
      },
      tags: [
        "content",
        "-i",
        "-n",
        "-A 1",
        "-B 2",
        "-C 3",
        "type ts",
        "head 12",
        "offset 4",
        "multiline",
      ],
    },
    {
      tool: "claude/Grep",
      input: { pattern: "needle", context: 5 },
      tags: ["-C 5"],
    },
    {
      tool: "claude/Grep",
      input: {
        pattern: "needle",
        output_mode: "files_with_matches",
        "-i": false,
        "-n": false,
        multiline: false,
      },
      tags: [],
    },
    {
      tool: "pi/grep",
      input: {
        pattern: "needle",
        ignoreCase: true,
        literal: true,
        context: 4,
        limit: 9,
      },
      tags: ["-i", "literal", "-C 4", "limit 9"],
    },
    {
      tool: "pi/grep",
      input: { pattern: "needle", ignoreCase: false, literal: false },
      tags: [],
    },
    {
      tool: "pi/find",
      input: { pattern: "*.ts", limit: 9 },
      tags: ["limit 9"],
    },
    {
      tool: "pi/ls",
      input: { path: "/src", limit: 9 },
      tags: ["limit 9"],
    },
    {
      tool: "pi/ls",
      input: { limit: 9 },
      tags: ["limit 9"],
    },
  ])(
    "moves $tool search flags into subtitle tags ($tags)",
    ({ tool, input, tags }) => {
      const root = roots.create();
      const view = renderInput(root, toolInputFixtures[tool]!, input);
      expect(tagsIn(root)).toEqual(tags);
      expect(view.body).toBeUndefined();
    },
  );

  function tagsIn(root: HTMLElement): string[] {
    return Array.from(
      root.querySelectorAll(".tool-subtitle-tag"),
      (tag) => tag.textContent,
    );
  }

  it.each([
    {
      tool: "codex/wait",
      tags: ["1.5s", "max 20"],
      leading: "cell sample-cell",
    },
    {
      tool: "codex/spawnAgent",
      tags: ["model sample-model", "effort sample-effort"],
    },
    {
      tool: "claude/Agent",
      input: { model: "haiku", effort: "low" },
      tags: ["model haiku", "effort low"],
      leading: "sample-agent",
    },
    {
      tool: "claude/Grep",
      input: {
        "-n": true,
        "-A": 2,
        "-B": 2,
        type: "md",
        head_limit: 40,
        multiline: true,
      },
      tags: [
        "content",
        "-i",
        "-n",
        "-A 2",
        "-B 2",
        "type md",
        "head 40",
        "multiline",
      ],
    },
    { tool: "claude/ToolSearch", tags: ["max 5"] },
  ])(
    "groups $tool trailing tags after its primary arguments",
    ({ tool, input, tags, leading }) => {
      const { name, driver, toolServer, sample } = toolInputFixtures[tool]!;
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        withTaskLinks(
          h(ToolCall, {
            name,
            driver,
            toolServer,
            input: { ...sample, ...input },
          }),
        ),
      );
      const header = root.querySelector(".tool-header")!;
      expect(header.querySelector(".tool-header-subtitle")).toBeNull();
      expect(header.querySelectorAll(".tool-subtitle-tags")).toHaveLength(1);
      const segment = header.querySelector(".tool-subtitle-tags")!;
      expect(header.lastElementChild).toBe(segment);
      expect(segment.querySelector("a, button, input, [tabindex]")).toBeNull();
      expect(Array.from(segment.children, (tag) => tag.className)).toEqual(
        tags.map(() => "tool-subtitle-tag"),
      );
      expect(Array.from(segment.children, (tag) => tag.textContent)).toEqual(
        tags,
      );
      expect(
        header.querySelector(":scope > .tool-subtitle-tag")?.textContent,
      ).toBe(leading);
      if (header.querySelector(".tool-path-wrap")) {
        expect(header.querySelector(":scope > .tool-path-wrap")).not.toBeNull();
      }
    },
  );

  it.each([
    { tool: "claude/Read", hasPath: true },
    {
      tool: "claude/Edit",
      input: {
        file_path: "/sample/edit.txt",
        old_string: "old",
        new_string: "new",
      },
      hasPath: true,
    },
    { tool: "claude/Edit", fixed: ["all"], hasPath: true },
    {
      tool: "claude/Bash",
      input: {
        command: "echo sample",
        description: "Sample shell description",
      },
    },
    { tool: "claude/Bash", fixed: ["background", "12s"] },
    { tool: "claude/TaskOutput", fixed: ["non-blocking", "23s"] },
    { tool: "cydo:UnsandboxedCommand", fixed: ["37s"] },
    { tool: "codex/fileChange", hasPath: true, fixed: ["Patch"] },
    {
      tool: "codex/wait",
      input: { cell_id: "sample-cell" },
      fixed: ["cell sample-cell"],
    },
    {
      tool: "agy/run_command",
      input: {
        CommandLine: "echo sample",
        IsDaemon: true,
        BypassSandbox: true,
        NotificationTimeoutSeconds: 4,
      },
      fixed: ["daemon", "unsandboxed", "4s"],
    },
    { tool: "agy/write_file", fixed: ["overwrite"], hasPath: true },
    {
      tool: "agy/write_file",
      input: {
        Path: "/sample/write.txt",
        Content: "sample content",
        Append: true,
      },
      fixed: ["append"],
      hasPath: true,
    },
    {
      tool: "agy/invoke_subagent",
      input: {
        TypeName: "research",
        Prompt: "Sample prompt",
        Workspace: "branch",
        Model: "pro",
      },
      fixed: ["research", "branch workspace", "model pro"],
    },
    {
      tool: "agy/schedule",
      fixed: ["60s", "max 3", "daemon", "exact", "cancel on any"],
    },
    { tool: "agy/generate_image", fixed: ["16:9"] },
    {
      tool: "agy/define_subagent",
      fixed: ["sample-agent", "write", "MCP", "subagents"],
    },
  ])(
    "keeps the original $tool header structure without a trailing segment",
    ({ tool, input, hasPath, fixed = [] }) => {
      const { name, driver, toolServer, sample } = toolInputFixtures[tool]!;
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        withTaskLinks(
          h(ToolCall, { name, driver, toolServer, input: input ?? sample }),
        ),
      );
      const header = root.querySelector(".tool-header")!;
      expect(
        header.querySelector(".tool-subtitle-tags, .tool-header-subtitle"),
      ).toBeNull();
      expect(
        Array.from(
          header.querySelectorAll(":scope > .tool-subtitle-tag"),
          (tag) => tag.textContent,
        ),
      ).toEqual(fixed);
      if (hasPath)
        expect(header.querySelector(":scope > .tool-path-wrap")).not.toBeNull();
    },
  );

  it.each([
    {
      tool: "copilot/grep",
      paths: ["/a", "/b"],
      scope: "/a, /b",
      flags: { "-i": true },
    },
    { tool: "copilot/glob", paths: "/src", scope: "/src", flags: {} },
  ])("shows $tool paths in the subtitle", ({ tool, paths, scope, flags }) => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures[tool]!, {
      pattern: "*.ts",
      paths,
      ...flags,
    });
    expect(root.textContent).toContain(scope);
    expect(tagsIn(root)).toEqual(tool === "copilot/grep" ? ["-i"] : []);
    expect(view.body).toBeUndefined();
  });

  it.each([
    { terminate: true, tags: ["cell c1", "1.5s", "terminate", "max 20"] },
    { terminate: false, tags: ["cell c1", "1.5s", "max 20"] },
  ])(
    "shows cell wait options when terminate is $terminate",
    ({ terminate, tags }) => {
      const root = roots.create();
      const view = renderInput(root, toolInputFixtures["codex/wait"]!, {
        cell_id: "c1",
        yield_time_ms: 1500,
        max_tokens: 20,
        terminate,
      });
      expect(tagsIn(root)).toEqual(expect.arrayContaining(tags));
      expect(tagsIn(root)).toHaveLength(tags.length);
      expect(view.body).toBeUndefined();
    },
  );

  it("shows a ToolSearch query and maximum in the subtitle", () => {
    const root = roots.create();
    const view = renderInput(root, {
      name: "ToolSearch",
      driver: "claude",
      sample: {
        query: "repository search",
        max_results: 5,
      },
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toContain(
      "repository search",
    );
    expect(tagsIn(root)).toEqual(["max 5"]);
    expect(view.body).toBeUndefined();
  });

  it.each([
    {
      background: true,
      tags: [
        "Explore",
        "model haiku",
        "effort low",
        "isolation worktree",
        "background",
      ],
    },
    {
      background: false,
      tags: ["Explore", "model haiku", "effort low", "isolation worktree"],
    },
  ])(
    "shows Agent options with run_in_background $background",
    ({ background, tags }) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures["claude/Agent"]!, {
        subagent_type: "Explore",
        description: "Inspect startup",
        prompt: "Find the server entry point",
        model: "haiku",
        effort: "low",
        isolation: "worktree",
        run_in_background: background,
      });
      expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
        "Inspect startup",
      );
      expect(tagsIn(root)).toEqual(expect.arrayContaining(tags));
      expect(tagsIn(root)).toHaveLength(tags.length);
      expect(root.querySelector(".markdown")?.textContent).toContain(
        "Find the server entry point",
      );
      expect(fieldLabels(root)).toEqual([]);
    },
  );

  it.each([
    { tool: "claude/Agent", key: "agentType" },
    { tool: "claude/Agent", key: "agent_type" },
  ])("uses the inline prompt and $key for $tool", ({ tool, key }) => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures[tool]!, {
      [key]: "Explore",
      prompt: "Inspect startup",
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
      "Inspect startup",
    );
    expect(tagsIn(root)).toContain("Explore");
    expect(view.body).toBeUndefined();
  });

  const textAtLimit = "x".repeat(80);
  const textOverLimit = textAtLimit + "y";
  const twoLines = "First line\n\nSecond line";

  it.each([
    { label: "80 characters", args: textAtLimit, inline: true },
    { label: "81 characters", args: textOverLimit, inline: false },
    { label: "multiple lines", args: twoLines, inline: false },
  ])("renders Skill arguments with $label", ({ args, inline }) => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures["claude/Skill"]!, {
      skill: "inspect",
      args,
    });
    const subtitle = root.querySelector(".tool-subtitle");
    expect(subtitle?.textContent).toContain("inspect");
    if (inline) {
      expect(subtitle?.textContent).toContain(args);
      expect(view.body).toBeUndefined();
    } else {
      expect(root.querySelector(".tool-input-formatted pre")?.textContent).toBe(
        args,
      );
    }
    expect(fieldLabels(root)).not.toContain("args:");
  });

  it.each([
    {
      name: "closeAgent",
      input: { receiverThreadIds: ["thread-1"] },
      subtitle: undefined,
    },
    { name: "wait", input: { receiverThreadIds: [] }, subtitle: undefined },
    {
      name: "subAgentActivity",
      input: {
        kind: "started",
        agentPath: "/agent",
        agentThreadId: "thread-1",
      },
      subtitle: "started /agent",
    },
  ])("omits redundant Codex $name input rows", ({ name, input, subtitle }) => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures[`codex/${name}`]!, input);
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(subtitle);
    expect(view.body).toBeUndefined();
  });

  it.each([
    {
      label: "inline",
      prompt: textAtLimit,
      firstLine: textAtLimit,
      detail: undefined,
    },
    {
      label: "long",
      prompt: textOverLimit,
      firstLine: textOverLimit,
      detail: textOverLimit,
    },
    {
      label: "multiline",
      prompt: twoLines,
      firstLine: "First line",
      detail: "Second line",
    },
  ])("renders a $label Codex spawn prompt", ({ prompt, firstLine, detail }) => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures["codex/spawnAgent"]!, {
      prompt,
      receiverThreadIds: ["thread-1"],
      model: "gpt-5",
      reasoningEffort: "high",
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(firstLine);
    expect(tagsIn(root)).toEqual(["model gpt-5", "effort high"]);
    if (detail === undefined) {
      expect(view.body).toBeUndefined();
    } else {
      expect(root.querySelector(".markdown")?.textContent).toContain(detail);
      expect(fieldLabels(root)).toEqual([]);
    }
  });

  it("shows the CyDo Answer question ID in a tag", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["cydo:Answer"]!, {
      qid: 12,
      message: "Proceed with the work",
    });
    expect(tagsIn(root)).toEqual(["Q12"]);
    expect(root.querySelector(".markdown")?.textContent).toContain(
      "Proceed with the work",
    );
    expect(fieldLabels(root)).toEqual([]);
  });

  it.each([
    { title: undefined, prompt: "Inspect startup", bodyText: undefined },
    {
      title: "Fix startup",
      prompt: "Inspect startup",
      bodyText: "Inspect startup",
    },
    { title: undefined, prompt: twoLines, bodyText: "Second line" },
  ])(
    "renders CreateTask with title $title and prompt $prompt",
    ({ title, prompt, bodyText }) => {
      const root = roots.create();
      const view = renderInput(root, toolInputFixtures["cydo:CreateTask"]!, {
        ...(title === undefined ? {} : { title }),
        prompt,
        entry_point: "agentic",
        start: true,
      });
      expect(root.querySelector(".tool-subtitle")?.textContent).toContain(
        title ?? prompt.split("\n", 1)[0],
      );
      expect(tagsIn(root)).toEqual(["agentic", "started"]);
      expect(fieldLabels(root)).toEqual([]);
      if (bodyText === undefined) {
        expect(view.body).toBeUndefined();
      } else {
        expect(root.querySelector(".markdown")?.textContent).toContain(
          bodyText,
        );
      }
    },
  );

  it.each([
    {
      tool: "codex/closeAgent",
      input: { receiverThreadIds: ["thread-1"] },
      hasBody: false,
    },
    { tool: "codex/spawnAgent", input: { prompt: twoLines }, hasBody: true },
    {
      tool: "claude/Skill",
      input: { skill: "inspect", args: twoLines },
      hasBody: true,
    },
    {
      tool: "cydo:CreateTask",
      input: { title: "Inspect startup", prompt: "Check initialization" },
      hasBody: true,
    },
  ])(
    "opens $tool by default when its arguments need a body: $hasBody",
    ({ tool, input, hasBody }) => {
      const { name, driver, toolServer } = toolInputFixtures[tool]!;
      const root = roots.create();
      roots.render(
        withTaskLinks(h(ToolCall, { name, driver, toolServer, input })),
        root,
      );

      const header = root.querySelector(".tool-header")!;
      expect(header.getAttribute("aria-expanded")).toBe(String(hasBody));
      expect(root.querySelector(".tool-input-formatted") !== null).toBe(
        hasBody,
      );
    },
  );

  const updateDiff = "@@ -1 +1 @@\n-old content\n+new content\n";

  it.each([
    {
      type: "add",
      tag: "Add",
      diff: "added content",
      selector: "pre.write-content",
      content: "added content",
    },
    {
      type: "delete",
      tag: "Delete",
      diff: "deleted content",
      selector: ".diff-removed",
      content: "deleted content",
    },
    {
      type: "update",
      tag: "Patch",
      diff: updateDiff,
      selector: ".diff-added",
      content: "new content",
    },
  ])(
    "renders the Codex $type operation distinctly",
    ({ type, tag, diff, selector, content }) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures["codex/fileChange"]!, {
        changes: [{ path: "/sample/change.txt", kind: { type }, diff }],
      });
      expect(root.querySelector(".tool-subtitle-tag")?.textContent).toBe(tag);
      expect(root.querySelector(selector)?.textContent).toContain(content);
      if (type === "update") {
        expect(root.querySelector(".diff-header")?.textContent).toContain(
          "@@ -1,1 +1,1 @@",
        );
        expect(root.querySelector(".diff-removed")?.textContent).toContain(
          "old content",
        );
      }
      if (type === "add") {
        expect(root.querySelector(".diff-view")).toBeNull();
      } else {
        expect(root.querySelector("pre.write-content")).toBeNull();
      }
      expect(fieldLabels(root)).toEqual([]);
    },
  );

  describe("taken patch text stays exactly reachable", () => {
    async function reachableSourceTexts(root: HTMLElement): Promise<string[]> {
      const sources = new Set<string>();
      const collect = () => {
        for (const pre of root.querySelectorAll("pre"))
          sources.add(pre.textContent);
      };
      collect();
      let toggle: HTMLButtonElement | null;
      while ((toggle = root.querySelector('[title="Show source"]')) !== null) {
        const button = toggle;
        await act(() => {
          button.click();
        });
        collect();
      }
      return [...sources];
    }

    const patchStart = "*** Begin Patch";
    const patchEnd = "*** End Patch";
    const section = "*** Add File: x.txt\n+patch content";
    const framedPatch = [patchStart, section, patchEnd].join("\n");
    const implicitDiff = "@@ -1 +1 @@\n-a\n+b";
    const explicitDiff = "@@ -1,1 +1,1 @@\n-a\n+b";
    const svg =
      '<svg xmlns="http://www.w3.org/2000/svg">\n<text>old</text>\n</svg>';
    const markdownDiff =
      "@@ -1,3 +1,3 @@\n # Heading\n-old paragraph\n+new paragraph\n keep line\n";
    const svgDiff =
      '@@ -1,3 +1,3 @@\n <svg xmlns="http://www.w3.org/2000/svg">\n-<text>old</text>\n+<text>new</text>\n </svg>';
    const fileChange = (type: string, path: string, diff: string) => ({
      changes: [{ path, kind: { type }, diff }],
    });

    const applyRows = [
      { name: "trailing spaces", source: framedPatch + "\n   " },
      {
        name: "leading spaces",
        source: "  \n--- a/x\n+++ b/x\n" + implicitDiff,
      },
      {
        name: "preamble and trailer",
        source: [
          patchStart,
          "sentinel preamble",
          section,
          patchEnd,
          "sentinel trailer",
        ].join("\n"),
      },
      { name: "missing end", source: [patchStart, section].join("\n") },
      { name: "missing begin", source: [section, patchEnd].join("\n") },
      {
        name: "repeated begin",
        source: [patchStart, patchStart, section, patchEnd].join("\n"),
      },
      {
        name: "truncated hunk",
        source: "--- a/wrong.txt\n+++ b/wrong.txt\n@@ -1,2 +1,2 @@\n-old\n+new",
      },
    ].map(({ name, source }) => ({
      name,
      key: "codex/apply_patch",
      input: { input: source },
      source,
      field: "input",
      preview: ".filechange-list",
      rendered: undefined,
    }));

    type RenderedContent = {
      selector: string;
      text: string;
      svgImage?: boolean;
    };
    const beforeImage = ".svg-diff-side:first-child img";

    const fileRows: Array<{
      name: string;
      type?: string;
      path?: string;
      source: string;
      preview?: string;
      rendered?: RenderedContent[];
    }> = [
      { name: "implicit hunk counts", source: implicitDiff },
      { name: "final newline", source: implicitDiff + "\n" },
      { name: "explicit hunk counts", source: explicitDiff },
      {
        name: "large original line number",
        source: "@@ -9007199254740993 +1 @@\n-old\n+new",
      },
      {
        name: "preamble",
        source: "sentinel before first hunk\n" + implicitDiff,
      },
      {
        name: "index metadata",
        source: "index a1234..b9876 100644\n" + implicitDiff,
      },
      {
        name: "hunk header suffix",
        source: implicitDiff.replace("@@\n", "@@ function name\n"),
      },
      {
        name: "missing newline marker",
        source: implicitDiff + "\n\\ No newline at end of file",
      },
      {
        name: "move trailer",
        source: implicitDiff + "\n\nMoved to: /sample/new.txt",
        preview: "pre.write-content",
      },
      {
        name: "file headers",
        source: "--- /x.txt\n+++ /x.txt\n" + implicitDiff,
      },
      {
        name: "incomplete hunk",
        source: implicitDiff.replace("-1 +1", "-1,2 +1,2"),
        preview: "pre.write-content",
      },
      {
        name: "add with LF",
        type: "add",
        source: "a\nb",
        preview: "pre.write-content",
      },
      {
        name: "add with CRLF",
        type: "add",
        source: "a\r\nb",
        preview: "pre.write-content",
      },
      { name: "delete with CRLF", type: "delete", source: "a\r\nb" },
      {
        name: "delete Markdown",
        type: "delete",
        path: "/x.md",
        source: "# Heading\n",
        preview: ".markdown-diff-wrap",
        rendered: [{ selector: ".markdown-diff h1", text: "Heading" }],
      },
      {
        name: "delete SVG",
        type: "delete",
        path: "/x.svg",
        source: svg,
        preview: ".markdown-diff-wrap",
        rendered: [
          { selector: beforeImage, text: "<text>old</text>", svgImage: true },
        ],
      },
      {
        name: "add Markdown",
        type: "add",
        path: "/x.md",
        source: "# Heading\n",
        preview: ".write-content-markdown",
      },
      {
        name: "add SVG",
        type: "add",
        path: "/x.svg",
        source: svg,
        preview: "img",
      },
      {
        name: "update Markdown",
        path: "/x.md",
        source: markdownDiff,
        preview: ".markdown-diff-wrap",
        rendered: [
          { selector: ".markdown-diff h1", text: "Heading" },
          { selector: ".markdown-diff", text: "new paragraph" },
        ],
      },
      {
        name: "update SVG",
        path: "/x.svg",
        source: svgDiff,
        preview: ".diff-view",
      },
    ];
    const codexRows = fileRows.map(
      ({
        name,
        type = "update",
        path = "/x.txt",
        source,
        preview = ".diff-view",
        rendered,
      }) => ({
        name,
        key: "codex/fileChange",
        input: fileChange(type, path, source),
        source,
        field: "diff",
        preview,
        rendered,
      }),
    );

    it.each([...applyRows, ...codexRows])(
      "preserves $key source for $name",
      async ({ key, input, source, field, preview, rendered }) => {
        const root = roots.create();
        renderInput(root, toolInputFixtures[key]!, input);
        expect(root.querySelector(preview)).not.toBeNull();
        expect(fieldRows(root, field)).toHaveLength(0);
        if (key === "codex/fileChange" && preview === ".diff-view") {
          expect(root.querySelector('[title="Show rendered"]')).toBeNull();
        }
        if (rendered) {
          const toggle = root.querySelector<HTMLButtonElement>(
            '[title="Show rendered"]',
          );
          if (toggle) {
            await act(() => {
              toggle.click();
            });
          }
          for (const { selector, text, svgImage } of rendered) {
            const element = root.querySelector(selector);
            const content = svgImage
              ? decodeURIComponent(element?.getAttribute("src") ?? "")
              : element?.textContent;
            expect(content).toContain(text);
          }
        }
        expect(await reachableSourceTexts(root)).toContain(source);
      },
    );

    it.each([
      { type: "update", left: implicitDiff, right: implicitDiff + "\n" },
      { type: "update", left: implicitDiff, right: explicitDiff },
      { type: "add", left: "a\nb", right: "a\r\nb" },
    ])(
      "distinguishes exact $type sources that have equivalent previews",
      async ({ type, left, right }) => {
        const leftRoot = roots.create();
        const rightRoot = roots.create();
        const fixture = toolInputFixtures["codex/fileChange"]!;
        renderInput(leftRoot, fixture, fileChange(type, "/x.txt", left));
        renderInput(rightRoot, fixture, fileChange(type, "/x.txt", right));
        const leftSources = await reachableSourceTexts(leftRoot);
        const rightSources = await reachableSourceTexts(rightRoot);
        expect(leftSources).toContain(left);
        expect(rightSources).toContain(right);
        expect(leftSources).not.toEqual(rightSources);
      },
    );

    it("shows the exact native Markdown patch and renders each chunk on demand", async () => {
      const root = roots.create();
      const section = [
        "*** Update File: guide.md",
        "-old intro",
        "+new intro",
        "",
        " Shared paragraph.",
        "@@ last paragraph",
        "-old ending",
        "+new ending",
        "*** End of File",
      ].join("\n");
      await act(() => {
        roots.render(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ApplyPatchChanges, {
              patchText: `*** Begin Patch\n${section}\n*** End Patch`,
              alwaysShowMeta: true,
            }),
          ),
          root,
        );
      });

      expect(root.querySelector(".filechange-list pre")?.textContent).toBe(
        section,
      );
      const toggle = root.querySelector<HTMLButtonElement>(
        'button[title="Show rendered"]',
      );
      expect(toggle).not.toBeNull();
      await act(() => {
        toggle!.click();
      });

      const chunks = [...root.querySelectorAll(".markdown-hunk-diff section")];
      expect(
        chunks.map((chunk) => chunk.querySelector(".diff-header")?.textContent),
      ).toEqual(["@@", "@@ last paragraph"]);
      expect(chunks[0]?.textContent).toContain("new intro");
      expect(chunks[1]?.textContent).toContain("new ending");
      expect(root.textContent).not.toContain("@@ -");
    });

    it("preserves the exact patch in the shared shell preview", async () => {
      const root = roots.create();
      const patchText = framedPatch + "\nsentinel trailer";
      roots.render(
        h(
          HighlightGateContext.Provider,
          { value: false },
          h(ApplyPatchChanges, { patchText, alwaysShowMeta: true }),
        ),
        root,
      );
      expect(root.querySelector(".filechange-list")).not.toBeNull();
      expect(await reachableSourceTexts(root)).toContain(patchText);
    });
  });

  const validAliasPatch =
    "*** Begin Patch\n*** Add File: /alias.txt\n+content\n*** End Patch";
  it.each([
    { input: applyPatchCompetingAliases, chosen: "input" },
    {
      input: { input: "   ", patchText: validAliasPatch },
      chosen: "patchText",
    },
    { input: { input: 5, patch: validAliasPatch }, chosen: "patch" },
    {
      input: {
        patch: validAliasPatch,
        diff: applyPatchCompetingAliases.patchText,
      },
      chosen: "patch",
    },
    { input: {}, chosen: undefined },
  ])(
    "shares apply_patch alias selection with file tracking ($chosen)",
    ({ input, chosen }) => {
      const root = roots.create();
      const view = renderInput(
        root,
        toolInputFixtures["codex/apply_patch"]!,
        input,
      );
      const trackedPaths = getNormalizedFilePaths(
        getApplyPatchFileChanges(input),
      );
      expect(view.filePaths ?? []).toEqual(trackedPaths);
      expect(fieldLabels(root)).toEqual(
        Object.keys(input)
          .filter((key) => key !== chosen)
          .map((key) => key + ":"),
      );
    },
  );

  it("keeps the complete Codex patch source available for rendered Markdown", async () => {
    const root = roots.create();
    const diff =
      "@@ -1,3 +1,3 @@\n # Heading\n-old paragraph\n+new paragraph\n keep line\n";
    renderInput(root, toolInputFixtures["codex/fileChange"]!, {
      changes: [{ path: "/sample/change.md", kind: { type: "update" }, diff }],
    });
    expect(root.querySelector(".diff-added")?.textContent).toContain(
      "new paragraph",
    );
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Show rendered"]')!.click();
    });
    expect(root.querySelector(".markdown-diff")?.textContent).toContain(
      "new paragraph",
    );
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Show source"]')!.click();
    });
    expect(root.querySelector("pre.write-content")?.textContent).toBe(diff);
  });

  it("keeps the Write source available when the Markdown preview omits it", async () => {
    const root = roots.create();
    const content = "# Sample heading\n\n<!-- source-only sentinel -->\n";
    renderInput(root, toolInputFixtures["claude/Write"]!, {
      file_path: "/sample/write.md",
      content,
    });
    expect(root.textContent).toContain("Sample heading");
    await act(() => {
      root.querySelector<HTMLButtonElement>('[title="Show source"]')!.click();
    });
    expect(root.querySelector("pre.write-content")?.textContent).toBe(content);
  });

  it.each([
    { status: "pending", label: "Pending" },
    { status: "in_progress", label: "In progress" },
    { status: "completed", label: "Completed" },
  ])(
    "labels the $status icon in TodoWrite and keeps TaskUpdate status in the subtitle",
    ({ status, label }) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures["claude/TodoWrite"]!, {
        todos: [{ content: "sample task", status }],
      });
      const icon = root.querySelector(
        `.todo-status.todo-${status} [role="img"]`,
      );
      expect(icon?.getAttribute("aria-label")).toBe(label);
      expect(fieldLabels(root)).not.toContain("status:");
      const view = renderInput(root, toolInputFixtures["claude/TaskUpdate"]!, {
        status,
      });
      expect(view.body).toBeUndefined();
      expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
        ` → ${status}`,
      );
      expect(fieldLabels(root)).not.toContain("status:");
    },
  );

  it("displays the deleted TaskUpdate status distinctly", () => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures["claude/TaskUpdate"]!, {
      status: "deleted",
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
      " → deleted",
    );
    expect(view.body).toBeUndefined();
    expect(fieldLabels(root)).not.toContain("status:");
  });

  it("leaves an empty TodoWrite array in the remainder", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["claude/TodoWrite"]!, { todos: [] });
    expect(fieldRows(root, "todos")[0]?.textContent).toBe("todos: []");
    expect(root.querySelector(".todo-list")).toBeNull();
  });

  it.each([
    {
      key: "copilot/view",
      field: "view_range",
      input: { path: "/sample/view.txt", view_range: [] },
    },
    { key: "codex/fileChange", field: "changes", input: { changes: [] } },
  ])(
    "keeps an unrenderable empty array visible for $key",
    ({ key, field, input }) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures[key]!, input);
      expect(fieldRows(root, field)[0]?.textContent).toBe(field + ": []");
    },
  );

  it("renders a free-text AskUserQuestion as a question", () => {
    const root = roots.create();
    const questions = [{ question: "Sample question", options: [] }];
    const fixture = toolInputFixtures["claude/AskUserQuestion"]!;
    renderInput(
      root,
      { ...fixture, ctx: { streaming: false, ask: { questions } } },
      { questions },
    );
    expect(
      root.querySelector(".ask-question .ask-question-text")?.textContent,
    ).toBe("Sample question");
    expect(root.querySelectorAll(".ask-question .ask-option")).toHaveLength(0);
  });

  it.each([
    {
      label: "renders only the valid prefix while streaming",
      streaming: true,
      renderedQuestions: ["First question"],
    },
    {
      label: "rejects the entire malformed list after completion",
      streaming: false,
      renderedQuestions: [],
    },
  ])("AskUserQuestion $label", ({ streaming, renderedQuestions }) => {
    const root = roots.create();
    const fixture = toolInputFixtures["claude/AskUserQuestion"]!;
    renderInput(
      root,
      { ...fixture, ctx: { streaming } },
      {
        questions: [
          { question: "First question", options: [] },
          { header: "Incomplete question" },
          { question: "Last question", options: [] },
        ],
      },
    );
    expect(
      Array.from(
        root.querySelectorAll(".ask-question-text"),
        (question) => question.textContent,
      ),
    ).toEqual(renderedQuestions);
  });

  it.each([
    { key: "claude/AskUserQuestion", field: "questions", label: "0 questions" },
    { key: "cydo:Task", field: "tasks", label: "0 tasks" },
  ])("shows the empty array count for $key", ({ key, field, label }) => {
    const root = roots.create();
    renderInput(root, toolInputFixtures[key]!, { [field]: [] });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(label);
    expect(fieldLabels(root)).not.toContain(field + ":");
  });

  it("renders an empty Codex update in the file preview", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["codex/fileChange"]!, {
      changes: [
        {
          path: "/sample/empty.txt",
          kind: { type: "update", move_path: null },
          diff: "",
        },
      ],
    });
    expect(root.querySelector("pre.write-content")?.textContent).toBe("");
    expect(fieldLabels(root)).toEqual([]);
  });

  it.each([
    ["empty.md", ".markdown-diff-wrap .markdown-diff-wrap"],
    ["empty.svg", 'img[alt="SVG preview"]'],
    ["empty.txt", "pre.write-content"],
  ])(
    "renders a preview body for an empty Codex add of %s",
    async (path, body) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures["codex/fileChange"]!, {
        changes: [{ path, kind: { type: "add" }, diff: "" }],
      });

      const preview = root.querySelector(body);
      expect(preview).not.toBeNull();
      if (path === "empty.md") {
        const toggle = preview!.querySelector<HTMLButtonElement>(
          'button[title="Show source"]',
        );
        expect(toggle).not.toBeNull();
        await act(() => {
          toggle!.click();
        });
        expect(preview!.querySelector("pre.write-content")?.textContent).toBe(
          "",
        );
      }
    },
  );

  it("shows a Codex rename destination", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["codex/fileChange"]!, {
      changes: [
        {
          path: "/a",
          kind: { type: "update", move_path: "/b" },
          diff: "@@ -1 +1 @@\n-a\n+b",
        },
      ],
    });
    const kind = fieldRows(root, "kind")[0]!;
    expect(fieldRows(root, "move_path").map((row) => row.textContent)).toEqual([
      "move_path: /b",
    ]);
    expect(kind.contains(fieldRows(root, "move_path")[0]!)).toBe(true);
  });

  it("distinguishes nested and change-level Codex move_path values", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["codex/fileChange"]!, {
      changes: [
        {
          path: "/a",
          kind: { type: "update", move_path: "/nested" },
          move_path: "/change",
          diff: updateDiff,
        },
      ],
    });
    const kind = fieldRows(root, "kind")[0]!;
    const [nested, topLevel] = fieldRows(root, "move_path");
    expect(nested?.textContent).toBe("move_path: /nested");
    expect(kind.contains(nested!)).toBe(true);
    expect(topLevel?.textContent).toBe("move_path: /change");
    expect(kind.contains(topLevel!)).toBe(false);
  });

  it("renders a whitespace-only Copilot intent as a generic field", () => {
    const root = roots.create();
    const intent = " \t  ";
    const view = renderInput(
      root,
      toolInputFixtures["copilot/report_intent"]!,
      { intent },
    );
    expect(view.subtitle).toBeNull();
    expect(fieldRows(root, "intent").map((row) => row.textContent)).toEqual([
      "intent: " + JSON.stringify(intent),
    ]);
  });

  it("exposes the header expansion state for subtitle wrapping", async () => {
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "report_intent",
        driver: "copilot",
        input: { intent: "First line\nSecond  line" },
      }),
      root,
    );
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    await act(() => {
      header.click();
    });
    expect(header.getAttribute("aria-expanded")).toBe("true");
    expect(header.querySelector(".tool-subtitle")?.textContent).toBe(
      "First line\nSecond  line",
    );
  });

  it("opens the apply_patch file from the alias that the subtitle decoded", async () => {
    const root = roots.create();
    const onViewFile = vi.fn();
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        h(ToolCall, {
          name: "apply_patch",
          driver: "codex",
          input: applyPatchCompetingAliases,
          onViewFile,
        }),
      ),
      root,
    );
    expect(
      root.querySelector(".tool-header .tool-subtitle-path")?.textContent,
    ).toBe("/first.txt");
    await act(() => {
      root.querySelector<HTMLButtonElement>(".tool-view-file")!.click();
    });
    expect(onViewFile).toHaveBeenCalledExactlyOnceWith("/first.txt");
  });

  it("opens the OpenCode patch rename destination", async () => {
    const { input, destination } = opencodeRenamePatch;
    const root = roots.create();
    const onViewFile = vi.fn();
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        h(ToolCall, { name: "patch", driver: "opencode", input, onViewFile }),
      ),
      root,
    );

    expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(
      destination,
    );
    await act(() => {
      root.querySelector<HTMLButtonElement>(".tool-view-file")!.click();
    });
    expect(onViewFile).toHaveBeenCalledExactlyOnceWith(destination);
  });

  it("opens the Codex fileChange path accepted by the view", async () => {
    const root = roots.create();
    const onViewFile = vi.fn();
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        h(ToolCall, {
          name: "fileChange",
          driver: "codex",
          input: {
            changes: [
              {
                path: "/first.txt",
                kind: { type: "invalid" },
                diff: "rejected",
              },
              {
                path: "/second.txt",
                kind: { type: "update" },
                diff: updateDiff,
              },
            ],
          },
          onViewFile,
        }),
      ),
      root,
    );
    expect(
      root.querySelector(".filechange-meta .tool-subtitle-path")?.textContent,
    ).toBe("/second.txt");
    await act(() => {
      root.querySelector<HTMLButtonElement>(".tool-view-file")!.click();
    });
    expect(onViewFile).toHaveBeenCalledExactlyOnceWith("/second.txt");
  });

  it("renders a published AskUserQuestion answer in its own question", () => {
    const root = roots.create();
    const fixture = toolInputFixtures["claude/AskUserQuestion"]!;
    const option = {
      label: "Sample option",
      description: "Sample description",
    };
    const questions = ["toString", "__proto__"].map((question) => ({
      header: "Sample question",
      question,
      options: [option],
      multiSelect: true,
    }));
    renderInput(
      root,
      {
        ...fixture,
        ctx: {
          streaming: false,
          ask: { questions, answers: [null, { joined: option.label }] },
        },
      },
      { questions },
    );
    const rendered = root.querySelectorAll(".ask-question");
    expect(rendered).toHaveLength(2);
    expect(rendered[0]!.querySelector(".ask-answer")).toBeNull();
    expect(
      rendered[1]!.querySelector(".ask-option-selected")?.textContent,
    ).toContain(option.label);
  });

  it.each(["claude/TaskGet", "claude/TaskUpdate"])(
    "keeps a numeric taskId in the remainder for %s",
    (key) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures[key]!, { taskId: 73 });
      expect(fieldRows(root, "taskId").map((row) => row.textContent)).toEqual([
        "taskId: 73",
      ]);
    },
  );

  it("renders the recorded OpenCode subagent input", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["opencode/subagent"]!);
    expect(root.querySelector(".tool-subtitle-tag")?.textContent).toBe(
      "general",
    );
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
      "test subtask",
    );
    expect(root.textContent).toContain("run command echo hello-child");
  });

  it("shows the OpenCode skill id only in the subtitle", () => {
    const root = roots.create();
    const fixture = toolInputFixtures["opencode/skill"]!;
    renderInput(root, fixture);
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(
      fixture.sample.id,
    );
    expect(fieldRows(root, "id")).toHaveLength(0);
  });

  it("reveals the generic OpenCode todos after opening the input", async () => {
    const root = roots.create();
    const { name, driver, sample } = toolInputFixtures["opencode/todowrite"]!;
    roots.render(
      h(ToolCall, {
        name,
        driver,
        input: sample,
        result: makeResult({}, "Todo saved"),
      }),
      root,
    );

    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(fieldRows(root, "todos")).toHaveLength(0);
    expect(root.querySelector(".tool-result-container")).toBeNull();

    await act(() => {
      header.click();
    });

    const rows = fieldRows(root, "todos");
    expect(rows).toHaveLength(1);
    expect(rows[0]?.querySelector(".field-value-block")?.textContent).toBe(
      JSON.stringify(sample.todos, null, 2),
    );
  });

  it("opens OpenCode todowrite input by default when an extra field is present", () => {
    const root = roots.create();
    const { name, driver, sample } = toolInputFixtures["opencode/todowrite"]!;
    roots.render(
      h(ToolCall, {
        name,
        driver,
        input: { ...sample, extra: "extra value" },
      }),
      root,
    );

    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    expect(fieldRows(root, "extra").map((row) => row.textContent)).toEqual([
      "extra: extra value",
    ]);
  });

  it.each([
    ["read", ".tool-subtitle-path", "nonexistent-file-for-fixture.txt"],
    ["write", "pre.write-content", "hello world"],
    ["edit", ".diff-added", "+ opencode"],
    [
      "patch",
      "pre.write-content",
      "*** Add File: sample.txt\n+sample patch content",
    ],
    ["glob", ".tool-subtitle-pattern", "**/*.txt"],
    ["grep", ".tool-subtitle-pattern", "hello"],
    ["webfetch", ".tool-subtitle", "https://example.com/notes"],
    ["websearch", ".tool-subtitle", "sample web search"],
    ["execute", "pre", 'console.log("sample script")'],
  ])(
    "renders the OpenCode %s input in its specialized view",
    (name, selector, text) => {
      const root = roots.create();
      renderInput(root, toolInputFixtures[`opencode/${name}`]!);
      expect(root.querySelector(selector)?.textContent).toBe(text);
    },
  );

  it("uses the successful OpenCode edit's recorded patch", () => {
    const fixture = toolInputFixtures["opencode/edit"]!;
    const result = makeResult(opencodeEditResult);
    const root = roots.create();
    renderInput(root, { ...fixture, ctx: { streaming: false, result } });
    const patch = root.querySelector("pre.write-content")?.textContent;
    expect(patch).toContain("-hello world");
    expect(patch).toContain("+hello opencode");
  });

  describe("OpenCode patch previews", () => {
    const fixture = toolInputFixtures["opencode/patch"]!;
    const wrapPatch = (body: string) =>
      `*** Begin Patch\n${body}\n*** End Patch`;

    it.each([
      ["Add", "added.txt", "*** Add File: added.txt\n+    indented\n+\ttext"],
      [
        "Patch",
        "notes.txt",
        "*** Update File: notes.txt\n@@ heading\n-old\n+new",
      ],
      [
        "Patch",
        "tail.txt",
        "*** Update File: tail.txt\n@@\n-old\n+new\n*** End of File",
      ],
      ["Delete", "gone.txt", "*** Delete File: gone.txt"],
      [
        "Move",
        "after.txt",
        "*** Update File: before.txt\n*** Move to: after.txt\n@@ heading\n-old\n+new",
      ],
      [
        "Move",
        "after.txt",
        "*** Update File: before.txt\n*** Move to: after.txt\n@@\n unchanged",
      ],
    ])(
      "renders a %s to %s from the original patch section %s",
      (label, path, section) => {
        const root = roots.create();
        renderInput(root, fixture, { patchText: wrapPatch(section) });

        expect(root.querySelector(".tool-subtitle-tag")?.textContent).toBe(
          label,
        );
        expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(
          path,
        );
        expect(root.querySelector(".filechange-list pre")?.textContent).toBe(
          section,
        );
      },
    );

    it("renders each file of a multi-file patch in input order", () => {
      const root = roots.create();
      const { add, move, patchText } = opencodeMultiFilePatch;
      renderInput(root, fixture, { patchText });

      expect(root.querySelector(".tool-subtitle")?.textContent).toBe("2 files");
      const rows = [...root.querySelectorAll(".filechange-change")];
      expect(
        rows.map(
          (row) =>
            row.querySelector(".filechange-meta .tool-subtitle-path")
              ?.textContent,
        ),
      ).toEqual(["new.txt", "after.txt"]);
      expect(rows.map((row) => row.querySelector("pre")?.textContent)).toEqual([
        add,
        move,
      ]);
    });

    it("shows the full input when a patch section is invalid", () => {
      const root = roots.create();
      const patchText = wrapPatch(
        "*** Add File: valid.txt\n+valid\n*** Update File: invalid.txt\n@@ heading",
      );
      renderInput(root, fixture, { patchText });

      expect(root.querySelector(".filechange-list")).toBeNull();
      expect(root.querySelector("pre.write-content")?.textContent).toBe(
        patchText,
      );
    });

    it("shows the full input for a move without a chunk", () => {
      const root = roots.create();
      const patchText = wrapPatch(
        "*** Update File: before.txt\n*** Move to: after.txt",
      );
      renderInput(root, fixture, { patchText });

      expect(root.querySelector(".tool-subtitle-tag")?.textContent).not.toBe(
        "Move",
      );
      expect(root.querySelector(".filechange-list")).toBeNull();
      expect(root.querySelector("pre.write-content")?.textContent).toBe(
        patchText,
      );
    });

    it("renders a CRLF patch with LF line endings in the preview", () => {
      const root = roots.create();
      const section = "*** Update File: notes.txt\n@@\n-old\n+new";
      renderInput(root, fixture, {
        patchText: wrapPatch(section).replaceAll("\n", "\r\n"),
      });

      expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(
        "notes.txt",
      );
      expect(root.querySelector(".filechange-list pre")?.textContent).toBe(
        section,
      );
    });

    it("preserves a Unicode line separator inside patch content", () => {
      const root = roots.create();
      const section = "*** Add File: notes.txt\n+before\u2028after";
      renderInput(root, fixture, { patchText: wrapPatch(section) });

      expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(
        "notes.txt",
      );
      expect(root.querySelector(".filechange-list pre")?.textContent).toBe(
        section,
      );
    });

    it("keeps the input patch preview after a successful result", () => {
      const root = roots.create();
      const section = "*** Update File: notes.txt\n@@ heading\n-old\n+new";
      const result = makeResult(
        {
          toolResult: {
            files: [
              {
                file: "notes.txt",
                patch:
                  "--- notes.txt\n+++ notes.txt\n@@ -3,1 +3,1 @@\n-old\n+new",
                status: "modified",
                additions: 1,
                deletions: 1,
              },
            ],
            truncated: false,
          },
        },
        "Success. Updated the following files:\nM notes.txt",
      );
      const view = toolInputView(
        "patch",
        undefined,
        "opencode",
        { patchText: wrapPatch(section) },
        { streaming: false, result },
      );
      roots.render(
        h(HighlightGateContext.Provider, { value: false }, view.body),
        root,
      );

      expect(root.querySelector(".filechange-list pre")?.textContent).toBe(
        section,
      );
    });
  });

  it.each([
    [0, "(1–2)"],
    [-3, "(3 from end, up to 2 lines)"],
    [4, "(4–5)"],
  ])("labels OpenCode read offset %i", (offset, range) => {
    const root = roots.create();
    const fixture = toolInputFixtures["opencode/read"]!;
    renderInput(root, fixture, { ...fixture.sample, offset, limit: 2 });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe(range);
  });

  it("consumes explicit CreateTask defaults without adding body rows", () => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures["cydo:CreateTask"]!, {
      prompt: "Sample task prompt",
      title: "",
      entry_point: "",
      project: "",
      start: false,
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toContain(
      "Sample task prompt",
    );
    expect(tagsIn(root)).toEqual(["draft"]);
    expect(view.body).toBeUndefined();
  });

  it("omits a body for a Skill with empty arguments", () => {
    const root = roots.create();
    const view = renderInput(root, toolInputFixtures["claude/Skill"]!, {
      skill: "inspect",
      args: "",
    });
    expect(root.querySelector(".tool-subtitle")?.textContent).toBe("inspect");
    expect(view.body).toBeUndefined();
  });

  it("shows a CyDo task type as text", () => {
    const root = roots.create();
    renderInput(root, toolInputFixtures["cydo:Task"]!);
    expect(root.querySelector(".tool-subtitle-tag")?.textContent).toBe(
      "research",
    );
  });
});

describe("claude/Bash subtitle badges", () => {
  it("renders each included Bash edit diff as an openable file row", () => {
    const html = renderClaudeBashEditDiff();

    expect(html.match(/class="filechange-change"/g)).toHaveLength(2);
    expect(html.match(/class="msg-action-btn tool-view-file"/g)).toHaveLength(
      2,
    );
    expect(html).toContain("impexp.d");
    expect(html).toContain("paths.d");
    expect(html).toContain("SerializedState");
    expect(html).not.toContain("unknown-result-fields");
    expect(html).not.toContain("bashEditDiff");
  });

  it("shows Bash availability and omitted-file metadata", () => {
    const render = (bashEditDiff: unknown) =>
      renderToString(
        h(ToolCall, {
          name: "Bash",
          driver: "claude",
          input: { command: "true" },
          result: makeResult({ toolResult: { bashEditDiff } }),
          onViewFile: () => {},
        }),
      );
    const unavailable = {
      ...bashEditDiff,
      unavailable: true,
      moreFiles: 2,
      changedFiles: [
        ...bashEditDiff.files.map((file) => file.filePath),
        "/omitted",
      ],
    };
    expect(render(unavailable)).toContain("2 more changed files not shown");
    expect(render(unavailable)).toContain("diff may be incomplete");
    expect(render(unavailable)).toContain("omitted");
    const omittedOnly = render({
      files: [],
      moreFiles: 2,
      changedFiles: ["/omitted"],
      unavailable: true,
    });
    expect(omittedOnly).toContain("2 more changed files not shown");
    expect(omittedOnly).toContain("omitted");
    expect(omittedOnly).toContain("diff may be incomplete");
    expect(
      render({ ...bashEditDiff, unavailable: true, moreFiles: 0 }),
    ).toContain("diff may be incomplete");
    expect(
      render({ files: [], moreFiles: 0, unavailable: true }),
    ).not.toContain("diff may be incomplete");
    expect(render({ files: [], moreFiles: 0, skipped: true })).not.toContain(
      "filechange-list",
    );
  });

  it("renders omitted Bash diff paths in separate sibling blocks", () => {
    const changedFiles = ["/workspace/first.txt", "/workspace/second.txt"];
    const container = document.createElement("div");
    container.innerHTML = renderClaudeBashEditDiff({
      files: [],
      moreFiles: changedFiles.length,
      changedFiles,
    });

    const paths = Array.from(
      container.querySelectorAll(".filechange-list .tool-subtitle-path"),
    );
    expect(paths.map((path) => path.textContent)).toEqual(changedFiles);

    const [first, second] = paths;
    const firstBlock = first!.closest("div")!;
    const secondBlock = second!.closest("div")!;
    expect(firstBlock).not.toBe(secondBlock);
    expect(firstBlock.parentElement).toBe(secondBlock.parentElement);
    expect(firstBlock.closest(".tool-input-field")).toBeNull();
    expect(secondBlock.closest(".tool-input-field")).toBeNull();
  });

  it("renders description only — no badge", () => {
    const html = renderBashInput({ command: "ls", description: "list files" });
    expect(html).toContain("list files");
    expect(html).not.toContain("tool-subtitle-tag");
  });

  it("renders background badge when run_in_background is true", () => {
    const html = renderBashInput({
      command: "ls",
      description: "list files",
      run_in_background: true,
    });
    expect(html).toContain("list files");
    expect(html).toContain("tool-subtitle-tag");
    expect(html).toContain("background");
  });

  it("renders timeout in seconds when >= 1000ms", () => {
    const html = renderBashInput({
      command: "ls",
      description: "list files",
      timeout: 900000,
    });
    expect(html).toContain("900s");
    expect(html).not.toContain("900000ms");
  });

  it("renders timeout in ms when < 1000ms", () => {
    const html = renderBashInput({
      command: "ls",
      description: "list files",
      timeout: 250,
    });
    expect(html).toContain("250ms");
  });

  it("renders both badges together", () => {
    const html = renderBashInput({
      command: "ls",
      description: "list files",
      run_in_background: true,
      timeout: 900000,
    });
    expect(html).toContain("background");
    expect(html).toContain("900s");
  });

  it("does not render run_in_background or timeout in KV body list", () => {
    const html = renderBashInput({
      command: "ls",
      description: "list files",
      run_in_background: true,
      timeout: 900000,
    });
    expect(html).not.toContain(">run_in_background<");
    expect(html).not.toContain(">timeout<");
  });
});

describe("codex/fileChange path copy buttons", () => {
  it("renders one copy button for single-file path subtitle", () => {
    const html = renderCodexFileChangeInput([
      { path: "src/main.ts", kind: { type: "add" }, diff: "" },
    ]);

    const root = document.createElement("div");
    root.innerHTML = html;
    const copyButtonCount = root.querySelectorAll(
      ".tool-path-wrap .btn-copy",
    ).length;
    expect(copyButtonCount).toBe(1);
    expect(html).toContain("tool-path-wrap");
  });

  it("renders one copy button per known path in multi-file rows", () => {
    const html = renderCodexFileChangeInput([
      { path: "src/a.ts", kind: { type: "add" }, diff: "first" },
      { path: "src/b.ts", kind: { type: "add" }, diff: "second" },
      { kind: { type: "delete" }, diff: "unattributed deletion" },
    ]);

    const root = document.createElement("div");
    root.innerHTML = html;
    const copyButtonCount = root.querySelectorAll(
      ".tool-path-wrap .btn-copy",
    ).length;
    expect(copyButtonCount).toBe(2);
    expect(html).toContain("unattributed deletion");
  });
});

async function renderShellInput(command: string): Promise<string> {
  await analyzeEmbedded(toolProgram("bash"), command);
  return renderToString(
    h(ToolCall, {
      name: "commandExecution",
      driver: "codex",
      input: { command },
      result: undefined,
    }),
  );
}

describe("codex/commandExecution command fidelity", () => {
  it("keeps a compound command when its completed action only describes the read", () => {
    const command =
      "sh -c \"wc -l /tmp/output.md && sed -n '1,520p' /tmp/output.md\"";
    const html = renderToString(
      h(ToolCall, {
        name: "commandExecution",
        driver: "codex",
        toolUseId: "tool-command-1",
        input: { command },
        result: makeResult({
          isError: false,
          toolResult: {
            status: "completed",
            exitCode: 0,
            commandActions: [
              {
                type: "read",
                command: "sed -n '1,520p' /tmp/output.md",
              },
            ],
          },
        }),
      }),
    );

    expect(html).toContain("wc -l");
    expect(html).toContain("sed -n");
  });
});

function renderCydoTaskInput(
  tasks: Array<Record<string, unknown>>,
  enrichment?: ItemEnrichment,
  taskTypes: TypeInfo[] = [],
): string {
  return renderToString(
    withTaskLinks(
      h(ToolCall, {
        name: "Task",
        toolServer: "cydo",
        driver: "claude",
        toolUseId: "tool-t1",
        input: { tasks },
        result: undefined,
        enrichment,
      }),
      { taskTypes, taskTypesFor: () => [] },
    ),
  );
}

function renderCydoTaskResult(name: string, taskItems: unknown[]): string {
  return renderCydoResultPayload(name, { tasks: taskItems });
}

function renderCydoResultPayload(name: string, payload: unknown): string {
  return renderToString(
    withTaskLinks(
      h(ToolCall, {
        name,
        toolServer: "cydo",
        driver: "claude",
        toolUseId: "tool-t1",
        input: {},
        result: {
          toolUseId: "tool-t1",
          content: [],
          isError: false,
          toolResult: payload,
        },
      }),
    ),
  );
}

function renderCydoAskUserQuestionResult(
  questions: AskQuestionData[],
  answers: AskData["answers"],
  comment?: string,
): string {
  return renderToString(
    cydoAskUserQuestionCall(
      questions,
      answers,
      "",
      undefined,
      "claude",
      comment,
    ),
  );
}

function cydoAskUserQuestionCall(
  questions: AskQuestionData[],
  answers: AskData["answers"],
  resultText = "",
  structuredResult?: Record<string, unknown>,
  driver: "claude" | "codex" = "claude",
  comment?: string,
) {
  return h(ToolCall, {
    name: "AskUserQuestion",
    toolServer: "cydo",
    driver,
    toolUseId: "tool-q1",
    input: { questions },
    ask: { questions, answers, comment },
    result: {
      toolUseId: "tool-q1",
      content: [{ type: "text", text: resultText }],
      isError: false,
      toolResult: structuredResult ?? [{ type: "text", text: resultText }],
    },
  });
}

describe("CyDo task spec headers", () => {
  beforeEach(() => {
    vi.stubGlobal("CSS", { escape: (value: string) => value });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("uses the linked row as the spec header", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskInput(
      [
        {
          task_type: "research",
          description: "Investigate the widget",
          prompt: "Review the issue",
        },
      ],
      { spawnedTids: new Map([[0, 42]]) },
    );

    const card = container.querySelector(".cydo-task-spec")!;
    const header = card.firstElementChild!;
    expect(
      header.matches('a.task-link-row[data-testid="cydo-task-spec-open"]'),
    ).toBe(true);
    expect(card.querySelectorAll("a")).toHaveLength(1);
    expect(header.getAttribute("href")).toBe("/task/42");
    expect(header.querySelector(".task-link-title")?.textContent).toBe(
      "Investigate the widget",
    );
    expect(header.textContent.match(/Investigate the widget/g)).toHaveLength(1);
    expect(
      header.querySelector(".task-link-icon .task-type-icon-research"),
    ).not.toBeNull();
  });

  it("shows a pending spec's description without navigation or status", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskInput(
      [
        {
          task_type: "flaky_investigator",
          description: "Investigate the widget",
          prompt: "Review the issue",
        },
      ],
      undefined,
      [{ name: "flaky_investigator", icon: "bug", allowed_agents: ["agent"] }],
    );

    const card = container.querySelector(".cydo-task-spec")!;
    const row = card.querySelector(".task-link-pending")!;
    expect(card.querySelector("a")).toBeNull();
    expect(row.querySelector(".task-type-icon-bug")).not.toBeNull();
    expect(row.querySelector(".task-link-title")?.textContent).toBe(
      "Investigate the widget",
    );
    expect(
      row.querySelector(".task-link-status, .task-link-chevron"),
    ).toBeNull();
  });

  it("only renders link for spec with matching childTid (multi-spec)", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskInput(
      [
        { task_type: "research", description: "ping0", prompt: "p0" },
        { task_type: "implement", description: "ping1", prompt: "p1" },
      ],
      { spawnedTids: new Map([[1, 99]]) },
    );

    const cards = container.querySelectorAll(".cydo-task-spec");
    expect(cards).toHaveLength(2);
    expect(cards[0]!.querySelector("a")).toBeNull();
    expect(cards[1]!.querySelector("a")?.getAttribute("href")).toBe("/task/99");
    expect(container.querySelectorAll('a[href^="/task/"]')).toHaveLength(1);
  });
});

describe("CyDo task result headers", () => {
  it.each([
    ["Ask", "answered", "Answered by"],
    ["Ask", "question", "Question from"],
    ["Ask", "success", "Task result from"],
    ["Request", "success", "Task result from"],
    ["Task", "success", null],
    ["Answer", "delivered", null],
  ])(
    "renders the %s %s result row with caption %s",
    (name, status, caption) => {
      const container = document.createElement("div");
      container.innerHTML = renderCydoTaskResult(name, [
        { tid: 99, status, title: "Title from payload", qid: 5 },
      ]);

      const card = container.querySelector(
        "[data-testid='tool-result'] .cydo-task-spec",
      )!;
      expect(
        card
          .querySelector('a.task-link-row[data-testid="cydo-task-spec-open"]')
          ?.getAttribute("href"),
      ).toBe("/task/99");
      expect(
        card.querySelector(".task-link-caption")?.textContent ?? null,
      ).toBe(caption);
      const fields = Array.from(
        card.querySelectorAll(".tool-input-field .field-label"),
        (field) => field.textContent,
      );
      expect(fields).toContain("qid:");
      expect(fields).not.toContain("title:");
    },
  );

  it.each([
    ["Ask", { status: "answered", tid: 99, qid: 5 }, "Answered by"],
    ["Task", { tasks: [{ status: "success", tid: 99 }] }, null],
  ] as const)(
    "preserves the task link and caption for a legacy wrapped %s result",
    (name, incomingEvent, caption) => {
      const container = document.createElement("div");
      container.innerHTML = renderCydoResultPayload(name, {
        incoming_event: incomingEvent,
      });
      const result = container.querySelector('[data-testid="tool-result"]')!;
      expect(
        result
          .querySelector('[data-testid="cydo-task-spec-open"]')
          ?.getAttribute("href"),
      ).toBe("/task/99");
      expect(
        result.querySelector(".task-link-caption")?.textContent ?? null,
      ).toBe(caption);
    },
  );

  it.each([
    { status: "running", legacy: true },
    { status: "in_progress", legacy: false },
  ])(
    "shows the $status outcome note before the incoming question",
    ({ status, legacy }) => {
      const note = legacy
        ? "Results for these will be returned by a later blocking Ask or Answer call."
        : "Sub-task 42 has started. Its result will be returned by a later blocking Ask or Answer call.";
      const container = document.createElement("div");
      container.innerHTML = renderCydoResultPayload("Task", {
        result: { tasks: [42], status, ...(legacy ? {} : { note }) },
        incoming_event: {
          status: "question",
          tid: 99,
          qid: 5,
          message: "Proceed?",
        },
        ...(legacy ? { note } : { interruption: "Returned early." }),
      });
      const result = container.querySelector('[data-testid="tool-result"]')!;
      expect(result.textContent).toContain(note);
      expect(result.textContent).toContain("Proceed?");
      expect(result.textContent.indexOf(note)).toBeLessThan(
        result.textContent.indexOf("Proceed?"),
      );
    },
  );
  it("shows the delivery note with an unrelated incoming question", () => {
    const note =
      "Results for these will be returned by a later blocking Ask or Answer call.";
    const container = document.createElement("div");
    container.innerHTML = renderCydoResultPayload("Task", {
      result: { tasks: [42], status: "in_progress", note },
      events: [
        { status: "question", tid: 99, qid: 5, message: "Proceed?" },
        { status: "answered", tid: 4, qid: 6, message: "Go ahead." },
      ],
    });
    const result = container.querySelector('[data-testid="tool-result"]')!;
    expect(result.textContent).toContain(note);
    expect(result.textContent).toContain("Proceed?");
    expect(result.textContent).toContain("Go ahead.");
    expect(result.querySelector('a[href="/task/99"]')).not.toBeNull();
    expect(result.querySelector('a[href="/task/4"]')).not.toBeNull();
  });

  it("shows both the last output and failure reason in a failed child card", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskResult("Task", [
      {
        tid: 99,
        status: "error",
        summary: "**Three records**\nFound in the report.",
        error: "Agent exited after running `scan`.\nPlease retry.",
        output_file: "/tmp/partial-report",
      },
    ]);

    const card = container.querySelector(
      "[data-testid='tool-result'] .cydo-task-spec",
    )!;
    const fields = new Map(
      Array.from(card.querySelectorAll(".tool-input-field")).map((row) => [
        row.querySelector(".field-label")?.textContent,
        row.querySelector(".field-value")?.textContent,
      ]),
    );
    expect(fields.get("summary:")).toBe(
      "**Three records**\nFound in the report.",
    );
    expect(fields.get("error:")).toBe(
      "Agent exited after running `scan`.\nPlease retry.",
    );
    expect(fields.get("output_file:")).toBe("/tmp/partial-report");
  });

  it("shows a legacy null summary as delivered", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskResult("Task", [
      { tid: 99, status: "error", summary: null, error: "Task killed" },
    ]);

    const fields = new Map(
      Array.from(
        container.querySelectorAll(".cydo-task-spec .tool-input-field"),
      ).map((row) => [
        row.querySelector(".field-label")?.textContent,
        row.querySelector(".field-value")?.textContent,
      ]),
    );
    expect(fields.get("summary:")).toBe("null");
    expect(fields.get("error:")).toBe("Task killed");
  });

  it("keeps the original result header for items without a task id", () => {
    const container = document.createElement("div");
    container.innerHTML = renderCydoTaskResult("Task", [
      {
        task_type: "research",
        description: "Investigate the widget",
        status: "success",
        title: "Result without a task id",
      },
    ]);

    const card = container.querySelector(
      "[data-testid='tool-result'] .cydo-task-spec",
    )!;
    const header = card.querySelector(".cydo-task-spec-header");
    expect(header?.querySelector(".tool-subtitle-tag")?.textContent).toBe(
      "research",
    );
    expect(header?.querySelector(".field-value")?.textContent.trim()).toBe(
      "Investigate the widget",
    );
    expect(card.querySelector("a")).toBeNull();
    const titleField = Array.from(
      card.querySelectorAll(".tool-input-field"),
    ).find(
      (field) => field.querySelector(".field-label")?.textContent === "title:",
    );
    expect(titleField?.querySelector(".field-value")?.textContent.trim()).toBe(
      "Result without a task id",
    );
  });

  const roots = ownedRoots();
  const multilineResult = "First line\n\nSecond line";

  it.each([
    ["scalar result", multilineResult, "result:"],
    ["fallback metadata", { details: multilineResult }, "details:"],
  ] as const)("preserves line breaks in %s", (_kind, item, label) => {
    const root = roots.create();
    root.innerHTML = renderCydoTaskResult("Answer", [item]);
    const stylesheet = document.createElement("style");
    stylesheet.textContent = styles.replace(/^@import .*;$/gm, "");
    root.appendChild(stylesheet);

    const field = root.querySelector(
      "[data-testid='tool-result'] .tool-input-field",
    )!;
    expect(field.querySelector(".field-label")?.textContent).toBe(label);
    const value = field.querySelector(".field-value")!;
    expect(value.textContent.trim()).toBe(multilineResult);
    expect(getComputedStyle(value).whiteSpace).toBe("pre-wrap");
  });
});

describe("cydo:AskUserQuestion result rendering", () => {
  const roots = ownedRoots();
  const regions = {
    header: "Regions",
    question: "Which regions?",
    multiSelect: true,
    options: [
      "East, Central",
      "East",
      'Quote "this". Done',
      "West",
      "**bold**",
    ].map((label) => ({ label, description: "" })),
  };
  const timing = {
    multiSelect: false,
    header: "Timing",
    question: "When?",
    options: [{ label: "Now", description: "" }],
  };
  const regionAnswer = {
    question: regions.question,
    selectedOptions: ["West"],
  };
  const timingAnswer = { question: timing.question, selectedOptions: ["Now"] };

  function answerPayload(answers: AskUserQuestionAnswer[]) {
    return {
      type: "ask_user_question_answers",
      answers,
      note: "Use the submitted answers.",
    };
  }

  function renderAnswers(
    answers: AskData["answers"],
    questions: AskQuestionData[] = [regions],
  ) {
    const container = document.createElement("div");
    container.innerHTML = renderCydoAskUserQuestionResult(questions, answers);
    return container;
  }

  function selectedLabels(container: HTMLElement) {
    return Array.from(
      container.querySelectorAll(".ask-option-selected .ask-option-label"),
      (label) => label.textContent,
    );
  }

  it("highlights only exact JSON selections with comma and quote labels", () => {
    const labels = ["East, Central", 'Quote "this". Done'];
    const container = renderAnswers([
      { ...regionAnswer, selectedOptions: labels },
    ]);

    expect(selectedLabels(container)).toEqual(labels);
  });

  it("renders structured custom text literally with its original whitespace", () => {
    const customText = 'Exclude  "West".\n\n- **first**\n- second  ';
    const container = renderAnswers([
      { ...regionAnswer, selectedOptions: [], customText },
    ]);

    const answer = container.querySelector(".ask-answer");
    expect(answer?.textContent).toBe(`Answer: ${customText}`);
    expect(answer?.querySelector("li, strong")).toBeNull();
  });

  it("renders legacy custom text literally with its original whitespace", () => {
    const customText = 'Exclude  "West" for now.\n\n- **first**\n- second  ';
    const container = document.createElement("div");
    container.innerHTML = renderCydoAskUserQuestionResult(
      [regions],
      [{ joined: customText }],
    );

    const answer = container.querySelector(".ask-answer");
    expect(answer?.textContent).toBe(`Answer: ${customText}`);
    expect(answer?.querySelector("li, strong")).toBeNull();
  });

  it("renders a comment literally with its original whitespace", () => {
    const comment = "Line one\n\n- **not bold**";
    const container = document.createElement("div");
    container.innerHTML = renderCydoAskUserQuestionResult(
      [regions],
      [regionAnswer],
      comment,
    );

    const text = container.querySelector(".ask-comment .user-text");
    expect(text?.textContent).toBe(comment);
    expect(text?.querySelector("li, strong")).toBeNull();
  });

  it("renders only the Notes row for a comment-only result", () => {
    const comment = "Revisit the options.";
    const container = document.createElement("div");
    container.innerHTML = renderCydoAskUserQuestionResult(
      [regions, timing],
      [regionAnswer, timingAnswer].map(({ question }) => ({
        question,
        selectedOptions: [],
      })),
      comment,
    );

    expect(container.querySelector(".ask-option-selected")).toBeNull();
    expect(container.querySelector(".ask-answer:not(.ask-comment)")).toBeNull();
    const rows = container.querySelectorAll(".ask-comment");
    expect(rows).toHaveLength(1);
    expect(rows[0]?.textContent).toBe(`Notes: ${comment}`);
  });

  it("renders selected labels literally in the answer row", () => {
    const container = renderAnswers([
      { ...regionAnswer, selectedOptions: ["**bold**"] },
    ]);

    expect(container.querySelector(".ask-answer-option")?.textContent).toBe(
      "**bold**",
    );
    expect(container.querySelector(".ask-answer strong")).toBeNull();
  });

  it.each(["claude", "codex"] as const)(
    "highlights answers from %s results without exposing structured metadata",
    async (driver) => {
      const payload = answerPayload([regionAnswer]);
      const resultText = JSON.stringify(payload);
      const root = roots.create();
      roots.render(
        h(
          HighlightGateContext.Provider,
          { value: false },
          cydoAskUserQuestionCall(
            [regions],
            [regionAnswer],
            resultText,
            driver === "claude"
              ? { content: resultText, structuredContent: payload }
              : payload,
            driver,
          ),
        ),
        root,
      );
      expect(selectedLabels(root)).toEqual(["West"]);

      await act(() => {
        root.querySelector<HTMLElement>(".tool-result-header")!.click();
      });
      expect(root.querySelector(".tool-result-container")).not.toBeNull();
      expect(root.querySelector(".unknown-result-fields")).toBeNull();
    },
  );

  it("recognizes comment and system guidance in Codex structured results", async () => {
    const payload = {
      type: "ask_user_question_answers",
      answers: [regionAnswer],
      comment: "Confirm the schedule too.",
      systemGuidance: "Use the submitted answers.",
    };
    const root = roots.create();
    roots.render(
      h(
        HighlightGateContext.Provider,
        { value: false },
        cydoAskUserQuestionCall(
          [regions],
          [regionAnswer],
          JSON.stringify(payload),
          payload,
          "codex",
          payload.comment,
        ),
      ),
      root,
    );

    await act(() => {
      root.querySelector<HTMLElement>(".tool-result-header")!.click();
    });
    expect(root.querySelector(".tool-result-container")).not.toBeNull();
    expect(root.querySelector(".unknown-result-fields")).toBeNull();
    expect(root.querySelector(".ask-comment")?.textContent).toContain(
      payload.comment,
    );
  });

  it("omits the answer row for an unanswered question", () => {
    const container = renderAnswers(
      [{ ...regionAnswer, selectedOptions: [] }, timingAnswer],
      [regions, timing],
    );

    const [first, second] = container.querySelectorAll(".ask-question");
    expect(first!.querySelector(".ask-answer")).toBeNull();
    expect(second!.querySelector(".ask-answer")?.textContent).toContain("Now");
  });

  it("highlights answered choices whose labels contain commas", () => {
    const q1 =
      "final_summaries (5 writers) and distilled_trade_ideas (6 writers) share one table via a discriminator column. To make 'wipe partition + insert' safe, which way?";
    const a1 =
      "Split one-table-per-asset. Also please add migration code. (I don't think we have a migration system so probably just an imperative migration.)";
    const q2 =
      "This is a multi-asset architectural refactor with several genuine design forks. How do you want to proceed?";
    const a2 = "Design doc first (Recommended)";
    const q3 =
      "hierarchy_nodes/edges is one graph built by 4 assets and read by ~14. It cannot cleanly be one-asset-one-table. How should it be treated?";
    const a3 = "Keep as shared accumulator, delete by level";

    const html = renderCydoAskUserQuestionResult(
      [
        {
          multiSelect: false,
          header: "Shared",
          question: q1,
          options: [
            {
              label: a1,
              description: "Split the result storage by asset.",
            },
            {
              label: "Keep shared table",
              description: "Keep discriminator-based writes.",
            },
          ],
        },
        {
          multiSelect: false,
          header: "Plan",
          question: q2,
          options: [
            {
              label: a2,
              description: "Write the design before implementation.",
            },
            {
              label: "Implement directly",
              description: "Start with code changes.",
            },
          ],
        },
        {
          multiSelect: false,
          header: "Cleanup",
          question: q3,
          options: [
            {
              label: "Delete by level",
              description: "Track state independently for each level.",
            },
            {
              label: a3,
              description:
                "Reuse a shared accumulator while pruning level data.",
            },
          ],
        },
      ],
      [{ joined: a1 }, { joined: a2 }, { joined: a3 }],
    );

    expect(html).toMatch(
      /class="ask-option ask-option-selected"><div class="ask-option-label">Split one-table-per-asset\. Also please add migration code\./,
    );
    expect(html).toMatch(
      /class="ask-option ask-option-selected"><div class="ask-option-label">Keep as shared accumulator, delete by level<\/div>/,
    );
    expect((html.match(/ask-option-selected/g) ?? []).length).toBe(3);
  });
});

function waitForHighlightedSource(element: Element | null) {
  expect(element).not.toBeNull();
  return actPoll({
    description: "highlighted source",
    ready: () => element?.querySelector("span[style*='color']") != null,
  });
}

async function joinShellInput(command: string) {
  // Call after the mount's synchronous effect flush. The hook and fixture
  // then join the same in-flight embedded analysis, including nested work.
  await act(async () => {
    await analyzeEmbedded(toolProgram("bash"), command);
  });
  await actStep();
}

function openShellResult(root: HTMLElement) {
  void act(() => {
    root.querySelector<HTMLElement>(".tool-result-header")!.click();
  });
  return actPoll(
    stepAfterReady({
      description: "opened shell result",
      ready: () => root.querySelector(".tool-result-container") !== null,
    }),
  );
}

describe("ToolCall shell source tree rendering", () => {
  warmHighlighting("bash", "python", "markdown", "d", "diff", "xml", "text");
  const roots = ownedRoots();

  it("keeps semantic-shell-write selector while rendering heredoc write via source tree view", async () => {
    const html = await renderShellInput("cat > README.md <<EOF\n# Title\nEOF");
    expect(html).toContain('data-testid="semantic-shell-write"');
    expect(html).toContain('data-testid="source-tree-input"');
  });

  it("keeps semantic-shell-script selector while rendering heredoc script via source tree view", async () => {
    const html = await renderShellInput("python - <<'PY'\nprint(\"hi\")\nPY");
    expect(html).toContain('data-testid="semantic-shell-script"');
    expect(html).toContain('data-testid="source-tree-input"');
  });

  it("preserves wrapper selector for wrapper source tree rendering", async () => {
    const html = await renderShellInput("zsh -lc 'cat README.md'");
    expect(html).toContain('data-testid="semantic-shell-wrapper-input"');
    expect(html).toContain('data-testid="source-tree-input"');
  });

  it("renders svg heredoc source tree blocks without spacer rows", async () => {
    const html = await renderShellInput(
      "cat > /tmp/a/output.svg <<'EOF'\n<svg></svg>\nEOF",
    );
    expect(html).toContain("source-tree-blocks");
    expect(html).toContain("source-tree-block-start");
    expect(html).toContain("source-tree-block-end");
    expect(html).toContain('title="Show source"');
    expect(html).toContain('alt="SVG preview"');
  });

  it("renders git log patch output with commit headers as a structured diff", async () => {
    const output = [
      "commit abc123",
      "Author: Test <test@test>",
      "",
      "    init",
      "",
      "diff --git a/README.md b/README.md",
      "new file mode 100644",
      "index 0000000..9daeafb",
      "--- /dev/null",
      "+++ b/README.md",
      "@@ -0,0 +1 @@",
      "+test",
      "",
    ].join("\n");
    const result = makeResult(
      {
        isError: false,
        toolResult: {
          status: "completed",
          exitCode: 0,
          command: "git log -p -1 --no-color -- README.md",
        },
      },
      [{ type: "text", text: output }],
    );

    const root = roots.create();
    const command = "git log -p -1 --no-color -- README.md";
    roots.render(
      h(ToolCall, {
        name: "commandExecution",
        driver: "codex",
        input: { command },
        result,
      }),
      root,
    );
    await joinShellInput(command);
    await openShellResult(root);

    const diff = root.querySelector('[data-testid="semantic-shell-diff"]');
    expect(diff?.querySelector(".diff-view")).toBeTruthy();
    expect(diff?.querySelector('[title="Show source"]')).toBeTruthy();
  });
});

it("throws when an accepted shell result has no output view", () => {
  expect(() =>
    renderToString(
      h(ToolCall, {
        name: "Bash",
        driver: "claude",
        input: { command: "cat unplanned.txt" },
        result: makeResult({ toolResult: { stdout: "hello\n" } }),
      }),
    ),
  ).toThrow("shell output steps do not define an unambiguous output plan");
});

describe("open tool input bodies", () => {
  const roots = ownedRoots();

  function expectVisibleBody(
    body: Element | null,
    key: string,
    input: Record<string, unknown>,
    context: string,
  ) {
    if (body === null || body.textContent.trim()) return;
    // The unified file preview deliberately supports empty Codex adds and updates.
    const { changes } = input;
    const change =
      key === "codex/fileChange" &&
      Array.isArray(changes) &&
      changes.length === 1
        ? decodeCodexFileChange(changes[0])
        : undefined;
    expect(
      change?.diff === "" &&
        (change.change.op === "add" || change.change.op === "update") &&
        body.querySelector(
          ".filechange-change > .markdown-diff-wrap > .code-pre-wrap > pre.write-content, " +
            '.filechange-change > .markdown-diff-wrap > .markdown-diff-wrap > button[title="Show source"]',
        ) !== null,
      context,
    ).toBe(true);
  }

  it.each(Object.entries(toolInputFixtures))(
    "%s shows content in input bands across streaming boundaries",
    async (key, { name, driver, toolServer, sample }) => {
      const root = roots.create();
      const raw = JSON.stringify(sample);
      const boundaries = [0];
      for (const match of raw.matchAll(/"(?:[^"\\]|\\.)*"|[[{,:]/g)) {
        const token = match[0];
        if (!token.startsWith('"')) boundaries.push(match.index + token.length);
      }
      boundaries.push(raw.length);
      const seen = new Set<string>();
      for (const end of boundaries) {
        const prefix = raw.slice(0, end);
        const input = toolInput({
          type: "tool_use",
          itemId: "1",
          creationOrder: 1,
          completed: false,
          name,
          driver,
          toolServer,
          text: prefix,
        });
        const decoded = JSON.stringify(input);
        if (seen.has(decoded)) continue;
        seen.add(decoded);
        const command = input.command ?? input.cmd ?? input.CommandLine;
        if (typeof command === "string")
          await analyzeEmbedded(toolProgram("bash"), command, "streaming");
        if (name === "exec" && typeof input.input === "string")
          await analyzeEmbedded(toolProgram("codex-code-mode"), input.input);
        await act(() => {
          roots.render(
            withTaskLinks(
              h(
                HighlightGateContext.Provider,
                { value: false },
                h(ToolCall, {
                  key: end,
                  name,
                  driver,
                  toolServer,
                  input,
                  streaming: true,
                }),
              ),
            ),
            root,
          );
        });
        const header = root.querySelector<HTMLElement>(".tool-header")!;
        if (header.getAttribute("aria-expanded") !== "true") {
          await act(() => {
            header.click();
          });
        }
        expect(header.getAttribute("aria-expanded")).toBe("true");
        expectVisibleBody(
          root.querySelector(".tool-call > .tool-input-formatted"),
          key,
          input,
          prefix,
        );
      }
    },
  );

  it.each(Object.entries(toolInputFixtures))(
    "%s shows content in finalized permission input bands",
    (key, { name, driver, toolServer, sample }) => {
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        withTaskLinks(
          h(PermissionPromptForm, {
            toolName: name,
            driver,
            tool_server: toolServer,
            input: sample,
            draft: { reasonOpen: false, reason: "" },
            onDraftEdit: () => {},
            onDraftSave: () => {},
            allowForSession: false,
            denyReason: true,
            onAllow: () => {},
            onAllowForSession: () => {},
            onDeny: () => {},
            onCancelTimeout: () => {},
          }),
        ),
      );
      expectVisibleBody(
        root.querySelector(".permission-prompt-input"),
        key,
        sample,
        key,
      );
    },
  );

  it("omits a streamed task placeholder row", () => {
    const input = toolInput({
      type: "tool_use",
      itemId: "1",
      creationOrder: 1,
      completed: false,
      name: "Task",
      driver: "claude",
      toolServer: "cydo",
      text: '{"tasks":[{',
    });
    expect(input).toEqual({ tasks: [{}] });
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, {
          name: "Task",
          driver: "claude",
          toolServer: "cydo",
          streaming: true,
          input,
        }),
      ),
    );
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it.each([
    { paths: ["/blank.txt"] },
    { paths: ["/blank.txt", "/also-blank.txt"] },
    { paths: ["/blank.txt", "/nonempty.txt"] },
  ])("shows Codex deletes for $paths", ({ paths }) => {
    const root = document.createElement("div");
    const changes = paths.map((path) => ({
      path,
      kind: { type: "delete" },
      diff: path === "/nonempty.txt" ? "deleted text" : "",
    }));
    root.innerHTML = renderToString(
      withTaskLinks(
        h(ToolCall, {
          name: "fileChange",
          driver: "codex",
          input: { changes },
        }),
      ),
    );
    const header = root.querySelector(".tool-header")!;
    const body = root.querySelector(".tool-input-formatted");
    if (paths.length === 1) {
      expect(header.querySelector(".tool-subtitle-tag")?.textContent).toBe(
        "Delete",
      );
      expect(
        header.querySelector(".tool-subtitle-path")?.textContent.trim(),
      ).toBe(paths[0]);
      expect(body).toBeNull();
      return;
    }
    expect(header.textContent).toContain("2 files");
    const rows = root.querySelectorAll(".filechange-change");
    expect(rows).toHaveLength(paths.length);
    expect(
      Array.from(
        rows,
        (row) =>
          row.querySelector(".filechange-meta .tool-subtitle-tag")?.textContent,
      ),
    ).toEqual(["Delete", "Delete"]);
    expect(
      Array.from(rows, (row) =>
        row
          .querySelector(".filechange-meta .tool-subtitle-path")
          ?.textContent.trim(),
      ),
    ).toEqual(paths);
  });

  it.each([
    { name: "search_fetch", toolServer: "kagi", input: {} },
    { name: "CronList", driver: "claude", input: {} },
    { name: "Task", toolServer: "cydo", input: { tasks: [] } },
    { name: "CreateTask", toolServer: "cydo", input: { title: "Review" } },
    { name: "CreateTask", toolServer: "cydo", input: { prompt: "Review" } },
    { name: "CreateTask", toolServer: "cydo", input: {}, streaming: true },
    { name: "TaskCreate", driver: "claude", input: {}, streaming: true },
    { name: "TaskUpdate", driver: "claude", input: {}, streaming: true },
    {
      name: "AskUserQuestion",
      driver: "claude",
      input: { questions: [] },
      streaming: true,
    },
    {
      name: "AskUserQuestion",
      toolServer: "cydo",
      input: { questions: [] },
      ask: { questions: [] },
    },
  ])("omits the input band for $name with $input", async (props) => {
    const root = roots.create();
    roots.render(withTaskLinks(h(ToolCall, props)), root);
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
    await act(() => {
      header.click();
    });
    expect(header.getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it.each([
    {
      name: "manage_task",
      driver: "agy",
      input: { Input: "" },
      field: "Input",
    },
    {
      name: "Write",
      driver: "claude",
      input: { file_path: "/empty.txt", content: "" },
      field: "content",
    },
    {
      name: "write",
      driver: "pi",
      input: { path: "/empty.txt", content: "" },
      field: "content",
    },
    {
      name: "write_file",
      driver: "agy",
      input: { Path: "/empty.txt", Content: "" },
      field: "Content",
    },
  ])(
    "shows an explicit blank string in a generic row for $name",
    ({ field, ...props }) => {
      const root = document.createElement("div");
      for (const value of ["", " \n"]) {
        root.innerHTML = renderToString(
          withTaskLinks(
            h(ToolCall, {
              ...props,
              input: { ...props.input, [field]: value },
            }),
          ),
        );
        expect(
          root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
        ).toBe("true");
        const body = root.querySelector(".tool-input-formatted");
        expect(body?.querySelector(".tool-input-field")?.textContent).toBe(
          field + ": " + JSON.stringify(value),
        );
        expect(body?.querySelector("pre")).toBeNull();
      }
    },
  );
});

describe("ToolCall semantic shell output", () => {
  warmHighlighting("bash", "python", "markdown", "d", "diff", "xml", "text");
  const roots = ownedRoots();
  beforeEach(() => {
    useRealShellSemantic = true;
  });
  afterEach(() => {
    useRealShellSemantic = false;
  });
  const svg = '<svg xmlns="http://www.w3.org/2000/svg"></svg>\n';
  const numberedSvg = `     1\t${svg}`;

  async function joinSemanticRender(command: string, start?: ShellStart) {
    // Output planning and source-tree analysis can finish independently.
    await act(async () => {
      await Promise.all([
        analyzeEmbedded(toolProgram("bash"), command),
        parseShellSemantic(command, start),
      ]);
    });
    await actStep();
  }

  async function mountDefaultResult(
    command: string,
    result: ToolResult,
    driver: "claude" | "codex" | "opencode" | "pi" = "claude",
  ): Promise<HTMLDivElement> {
    const root = roots.create();
    const name = {
      claude: "Bash",
      codex: "commandExecution",
      opencode: "shell",
      pi: "bash",
    }[driver];
    roots.render(
      h(ToolCall, {
        name,
        driver,
        toolUseId: result.toolUseId,
        input: { command },
        result,
      }),
      root,
    );
    await joinSemanticRender(command);
    return root;
  }

  async function mountResult(
    command: string,
    result: ToolResult,
    driver: "claude" | "codex" | "opencode" | "pi" = "claude",
  ): Promise<HTMLDivElement> {
    const root = await mountDefaultResult(command, result, driver);
    if (!root.querySelector(".tool-result-container")) {
      await openShellResult(root);
    }
    return root;
  }

  it.each([
    {
      driver: "pi",
      command: "git show HEAD:docs/example.md",
      result: makeResult({}, [
        { type: "text", text: "# Pi bash output\n\n3. Keep the marker\n" },
      ]),
      title: "Pi bash output",
    },
    {
      driver: "opencode",
      command: opencodeShellSemantic.read.command,
      result: makeResult(
        { toolResult: opencodeShellSemantic.toolResult },
        opencodeShellSemantic.read.content,
      ),
      title: "Shell output",
    },
  ] as const)(
    "renders $driver shell output as a Git object read",
    async ({ driver, command, result, title }) => {
      const root = await mountResult(command, result, driver);
      expect(
        root.querySelector('[data-testid="semantic-shell-read"] h1')
          ?.textContent,
      ).toBe(title);
      // OpenCode's Markdown gutter handling is covered separately from F3.
      if (driver === "pi") {
        expect(
          root.querySelector(
            '[data-testid="semantic-shell-read"] ol[start="3"] > li',
          )?.textContent,
        ).toBe("Keep the marker");
      }
    },
  );

  it.each([
    { ...opencodeShellSemantic.emptyDiff, view: "semantic-shell-diff" },
    { ...opencodeShellSemantic.emptyRead, view: "semantic-shell-read" },
  ])(
    "keeps the empty OpenCode $command result as plain text",
    async ({ command, content, view }) => {
      const root = await mountResult(
        command,
        makeResult({ toolResult: opencodeShellSemantic.toolResult }, content),
        "opencode",
      );
      expect(root.querySelector(`[data-testid="${view}"]`)).toBeNull();
      expect(root.querySelector("pre.tool-result")?.textContent).toBe(content);
    },
  );

  it("gets the fallback for null semantic stdout from the shell registry", async () => {
    const result = makeResult({}, [
      { type: "text", text: "first" },
      { type: "text", text: "second" },
    ]);
    const shell = toolViews["claude/Bash"]!.shell!;
    const stdout = vi.spyOn(shell, "stdout");
    const root = await mountDefaultResult("cat a.d", result);
    expect(stdout).toHaveBeenCalledWith(result);
    expect(stdout).toHaveBeenCalledWith(result, "fallback");
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(
      "firstsecond",
    );
  });

  it("renders a recorded OpenCode shell command and output", async () => {
    const command = toolInputFixtures["opencode/shell"]!.sample
      .command as string;
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "shell",
        driver: "opencode",
        input: {
          command,
          workdir: "/workspace/docs",
          background: true,
          timeout: 2500,
        },
        result: makeResult(
          { toolResult: { status: "completed", truncated: false, exit: 0 } },
          "hello-shell\n",
        ),
      }),
      root,
    );
    await joinSemanticRender(command);
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(header.getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".tool-input-formatted")?.textContent).toContain(
      command,
    );
    expect(root.querySelector(".tool-result-container")?.textContent).toContain(
      "hello-shell",
    );
    function expectOptions() {
      expect(header.querySelector(".tool-subtitle-path")?.textContent).toBe(
        "/workspace/docs",
      );
      expect(
        Array.from(
          header.querySelectorAll(".tool-subtitle-tag"),
          (tag) => tag.textContent,
        ),
      ).toEqual(["background", "2.5s"]);
    }
    expectOptions();
    await act(() => {
      header.click();
    });
    expect(header.getAttribute("aria-expanded")).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
    expectOptions();
  });

  const backgroundNotice = "Command moved to the background";
  // Result data from tests/data/opencode/background-shell.sse.ndjson:15.
  const opencodeRunningMetadata = {
    status: "running",
    truncated: false,
    shellID: "sh_27b716a1e001eoGAEa7s3KBAgI",
    pid: 350,
  };
  const opencodeRunningText = [
    "Command moved to the background (shell ID: sh_27b716a1e001eoGAEa7s3KBAgI).\nPID: 350\nOutput is streaming to: /tmp/nix-shell.deGT8D/opencode-record-Vb3uGC/xdg-data/opencode/shell/2e08bfd37f4f73fc3cc06826113f9c8d9d315981/sh_27b716a1e001eoGAEa7s3KBAgI.out",
    "You will be notified automatically when the command finishes. The notification will include the command's output. Unless the user explicitly asks otherwise, DO NOT poll for completion, even if you need the final result to continue. Repeatedly sleeping and reading or searching the output file is polling, not useful work. You may read the current output if it lets you do useful work now, but do not repeatedly check it while waiting for the command to finish. Keep working on anything that does not depend on the result. If you have nothing else to do, end your response; you will be resumed automatically when the command finishes.",
  ].join("\n");
  const backgroundResults = {
    claude: makeResult(
      { toolResult: { stdout: "", backgroundTaskId: "bg-1" } },
      backgroundNotice,
    ),
    opencode: makeResult(
      { toolResult: opencodeRunningMetadata },
      opencodeRunningText,
    ),
  };

  it.each(
    (["claude", "opencode"] as const).flatMap((driver) =>
      [
        "git show HEAD:docs/example.md",
        "git diff",
        "cat > README.md <<EOF\n# Title\nEOF",
      ].map((command) => ({ driver, command })),
    ),
  )(
    "opens the $driver background notice for $command",
    async ({ driver, command }) => {
      const result = backgroundResults[driver];
      const root = roots.create();
      const props = {
        name: driver === "claude" ? "Bash" : "shell",
        driver,
        toolUseId: result.toolUseId,
        input: { command },
      };
      roots.render(h(ToolCall, props), root);
      await joinSemanticRender(command);

      roots.render(h(ToolCall, { ...props, result }), root);
      await actStep();

      const output = root.querySelector(".tool-result-container");
      expect(output, "result should be open by default").not.toBeNull();
      expect(output!.textContent).toContain(backgroundNotice);
      expect(
        output!.querySelector(
          '[data-testid="semantic-shell-read"], [data-testid="semantic-shell-diff"]',
        ),
      ).toBeNull();
    },
  );

  it("shows an interrupted OpenCode shell error with a shell ID", async () => {
    const message = "Command interrupted by the user.";
    const result = makeResult(
      {
        isError: true,
        toolResult: {
          interrupted: true,
          shellID: opencodeRunningMetadata.shellID,
          notice: message,
        },
      },
      message,
    );
    expect(toolViews["opencode/shell"]?.shell?.backgrounded?.(result)).toBe(
      false,
    );
    const root = await mountDefaultResult(
      "git show HEAD:docs/example.md",
      result,
      "opencode",
    );
    expect(
      root.querySelector(".tool-error .tool-result-container")?.textContent,
    ).toContain(message);
  });

  async function mountShellInRepo({
    command,
    workdir,
    driver = "opencode",
    result,
  }: {
    command: string;
    workdir?: string;
    driver?: "opencode" | "claude";
    result?: ToolResult;
  }) {
    const root = roots.create();
    roots.render(
      h(
        LocalFileContext.Provider,
        {
          value: {
            tid: 7,
            baseDir: "/repo",
            agentCwd: "/repo",
            ancestorPaths: [],
          },
        },
        h(ToolCall, {
          driver,
          name: driver === "opencode" ? "shell" : "Bash",
          toolUseId: result?.toolUseId ?? "shell-in-repo",
          input: workdir === undefined ? { command } : { command, workdir },
          result,
        }),
      ),
      root,
    );
    await joinSemanticRender(
      command,
      driver === "opencode" ? { agentCwd: "/repo", workdir } : undefined,
    );
    return root;
  }

  it.each(["dev", "/repo/dev"])(
    "classifies an OpenCode input write from %s",
    async (workdir) => {
      const root = await mountShellInRepo({
        command: "cat >null <<'EOF'\ntext\nEOF",
        workdir,
      });
      expect(
        root.querySelector('[data-testid="semantic-shell-write"]'),
      ).not.toBeNull();
    },
  );

  it.each(["dev", "/repo/dev"])(
    "renders an OpenCode result plan from %s",
    async (workdir) => {
      const root = await mountShellInRepo({
        command: "cat f.md 2>stdout",
        workdir,
        result: makeResult(
          { toolResult: opencodeShellSemantic.toolResult },
          opencodeShellSemantic.plan.content,
        ),
      });
      expect(
        root.querySelector('[data-testid="semantic-shell-output"]'),
      ).not.toBeNull();
    },
  );

  it.each([
    {
      driver: "opencode",
      workdir: "sub",
      target: "/repo/sub/f",
      hasPlan: true,
    },
    {
      driver: "opencode",
      workdir: undefined,
      target: "/repo/f",
      hasPlan: true,
    },
    { driver: "claude", workdir: undefined, target: "/repo/f", hasPlan: false },
  ] as const)(
    "applies the $driver cwd contract to readback with workdir $workdir",
    async ({ driver, workdir, target, hasPlan }) => {
      const stdout = "-rw-r--r-- 1 user user 5 Jan 1 00:00 f\ntext\n";
      const result =
        driver === "opencode"
          ? makeResult({ toolResult: opencodeShellSemantic.toolResult }, stdout)
          : makeResult({ toolResult: { stdout } });
      const root = await mountShellInRepo({
        command: `ls -l f && sed -n '1,2p' ${target}`,
        workdir,
        driver,
        result,
      });
      expect(
        root.querySelector('[data-testid="semantic-shell-output"]') !== null,
      ).toBe(hasPlan);
    },
  );

  it.each([undefined, "nested"])(
    "keeps the visible OpenCode shell labels for workdir %s",
    async (workdir) => {
      const root = await mountShellInRepo({
        command: "cat README.md",
        workdir,
        result: makeResult(
          { toolResult: opencodeShellSemantic.toolResult },
          "# Shell output\n\n[README.md](./README.md)\n",
        ),
      });
      expect(root.querySelector(".tool-header")?.textContent.trim()).toBe(
        workdir === undefined ? "shell" : "shellnested",
      );
      expect(
        root
          .querySelector('[data-testid="semantic-shell-output"]')
          ?.textContent.trim(),
      ).toBe("Shell outputREADME.md");
    },
  );

  it("renders historical Git object Markdown with inert local references", async () => {
    const command = "git show HEAD:docs/example.md";
    const result = makeResult({
      toolResult: {
        stdout: "# Title\n\n[Notes](./notes.txt) ![Diagram](./diagram.png)",
      },
    });
    const root = roots.create();
    roots.render(
      h(
        LocalFileContext.Provider,
        {
          value: {
            tid: 7,
            baseDir: "/repo/web",
            ancestorPaths: [],
            openInFileViewer() {},
          },
        },
        h(ToolCall, {
          name: "Bash",
          driver: "claude",
          toolUseId: result.toolUseId,
          input: { command },
          result,
        }),
      ),
      root,
    );
    await joinSemanticRender(command);
    if (!root.querySelector(".tool-result-container")) {
      await openShellResult(root);
    }
    const markdown = root.querySelector(
      '[data-testid="semantic-shell-read"] .markdown',
    );
    expect(markdown?.textContent).toContain("Title");
    expect(markdown?.textContent).toContain("Notes Diagram");
    expect(markdown?.querySelector("a, img, .local-file-expansion")).toBeNull();
  });

  it.each([
    {
      driver: "opencode",
      name: "shell",
      input: { command: "cat README.md", workdir: "/repo/sub" },
      expectedPath: "/repo/sub/README.md",
    },
    {
      driver: "opencode",
      name: "shell",
      input: { command: "cat README.md", workdir: "nested" },
      expectedPath: "/repo/nested/README.md",
    },
    {
      driver: "opencode",
      name: "shell",
      input: { command: "cat README.md", workdir: " " },
      expectedPath: "/repo/ /README.md",
    },
    {
      driver: "opencode",
      name: "shell",
      input: { command: "cat README.md", workdir: "~literal" },
      expectedPath: "/repo/~literal/README.md",
    },
    {
      driver: "claude",
      name: "Bash",
      input: { command: "cd /repo/sub && cat README.md" },
      expectedPath: "/repo/sub/README.md",
    },
  ] as const)(
    "$driver shell output opens the resolved $expectedPath link",
    async ({ driver, name, input, expectedPath }) => {
      const stdout = "[README.md](./README.md)\n";
      const result =
        driver === "claude"
          ? makeResult({ toolResult: { stdout } })
          : makeResult(
              { toolResult: opencodeShellSemantic.toolResult },
              stdout,
            );
      const openInFileViewer = vi.fn();
      const root = roots.create();
      roots.render(
        h(
          LocalFileContext.Provider,
          {
            value: {
              tid: 7,
              baseDir: "/repo",
              agentCwd: "/repo",
              ancestorPaths: [],
              openInFileViewer,
            },
          },
          h(ToolCall, {
            name,
            driver,
            input,
            toolUseId: result.toolUseId,
            result,
          }),
        ),
        root,
      );
      await joinSemanticRender(
        input.command,
        driver === "opencode"
          ? { agentCwd: "/repo", workdir: input.workdir }
          : undefined,
      );

      const open = root.querySelector<HTMLButtonElement>(
        '[data-testid="semantic-shell-output"] button[title="Open in file viewer"]',
      );
      expect(open).not.toBeNull();
      await act(() => {
        open!.click();
      });
      expect(openInFileViewer.mock.calls).toEqual([[expectedPath]]);
    },
  );

  it("updates the result file link when only the workdir changes", async () => {
    const command = "cat README.md";
    const result = makeResult(
      { toolResult: opencodeShellSemantic.toolResult },
      "[README.md](./README.md)\n",
    );
    const openInFileViewer = vi.fn();
    const value = {
      tid: 7,
      baseDir: "/repo",
      agentCwd: "/repo",
      ancestorPaths: [],
      openInFileViewer,
    };
    const root = roots.create();

    for (const workdir of ["/first", "/second", "/first"]) {
      roots.render(
        h(
          LocalFileContext.Provider,
          { value },
          h(ToolCall, {
            driver: "opencode",
            name: "shell",
            toolUseId: result.toolUseId,
            input: { command, workdir },
            result,
          }),
        ),
        root,
      );
      await joinSemanticRender(command, { agentCwd: value.agentCwd, workdir });
      const open = root.querySelector<HTMLButtonElement>(
        '[data-testid="semantic-shell-output"] button[title="Open in file viewer"]',
      );
      expect(open).not.toBeNull();
      await act(() => {
        open!.click();
      });
    }

    expect(openInFileViewer.mock.calls).toEqual([
      ["/first/README.md"],
      ["/second/README.md"],
      ["/first/README.md"],
    ]);
  });

  it("updates the input write classification when only the workdir changes", async () => {
    const command = "cat > README.md <<EOF\n# Title\nEOF";
    const root = roots.create();

    for (const [workdir, isWrite] of [
      ["/first", true],
      ["/second", true],
      ["~/unknown", false],
      ["/first", true],
    ] as const) {
      roots.render(
        h(ToolCall, {
          driver: "opencode",
          name: "shell",
          toolUseId: "workdir-write",
          input: { command, workdir },
        }),
        root,
      );
      await joinSemanticRender(command, { agentCwd: undefined, workdir });
      expect(
        root.querySelector('[data-testid="semantic-shell-write"]') !== null,
        workdir,
      ).toBe(isWrite);
    }
  });

  it.each(["", " "])(
    "shows the explicit blank workdir %j as a quoted input field",
    async (workdir) => {
      const command = "cat a.d";
      const root = roots.create();
      roots.render(
        h(ToolCall, {
          name: "shell",
          driver: "opencode",
          toolUseId: "blank-workdir",
          input: { command, workdir },
        }),
        root,
      );
      await joinSemanticRender(command, { agentCwd: undefined, workdir });
      expect(root.querySelector(".tool-input-field")?.textContent).toBe(
        `workdir: ${JSON.stringify(workdir)}`,
      );
    },
  );

  it("keeps a Git diff collapsed until the result is opened", async () => {
    const stdout = [
      "diff --git a/a.d b/a.d",
      "--- a/a.d",
      "+++ b/a.d",
      "@@ -1 +1 @@",
      "-int oldValue;",
      "+int newValue;",
      "",
    ].join("\n");
    const root = await mountDefaultResult(
      "git diff",
      makeResult({ toolResult: { stdout } }),
    );
    expect(root.querySelector(".tool-result-container")).toBeNull();
    await openShellResult(root);
    expect(
      root.querySelector('[data-testid="semantic-shell-diff"] .diff-view'),
    ).not.toBeNull();
  });

  it.each([
    {
      driver: "codex",
      command: "cat a.d",
      result: makeResult({
        toolResult: {
          aggregatedOutput: "int value;\n",
          commandActions: [{ type: "read", path: "a.d" }],
        },
      }),
    },
    {
      driver: "opencode",
      command: opencodeShellSemantic.plan.command,
      result: makeResult(
        { toolResult: opencodeShellSemantic.toolResult },
        opencodeShellSemantic.plan.content,
      ),
    },
  ] as const)(
    "opens a $driver file output plan by default",
    async ({ driver, command, result }) => {
      const root = await mountDefaultResult(command, result, driver);
      expect(
        root.querySelector('[data-testid="semantic-shell-block-0"] pre')
          ?.textContent,
      ).toBe("int value;\n");
    },
  );

  it("leaves output visible by default for a heredoc write with an unquoted expansion", async () => {
    const command = "cat > b.txt <<B\n$X\nB";
    const stdout = "heredoc output\n";
    const root = await mountDefaultResult(
      command,
      makeResult({ toolResult: { stdout } }, stdout),
    );

    expect(
      root.querySelector('[data-testid="source-tree-input"]'),
    ).not.toBeNull();
    expect(
      root.querySelector('[data-testid="semantic-shell-write"]'),
    ).toBeNull();
    expect(
      root.querySelector(".tool-result-container")?.textContent ?? "",
    ).toContain(stdout.trim());
  });

  it("renders a literal banner before Markdown file rows", async () => {
    const root = await mountResult(
      'echo "--- a.md ---" && cat a.md',
      makeResult({ toolResult: { stdout: "--- a.md ---\n# T\n" } }),
    );

    const banner = root.querySelector(
      '[data-testid="semantic-shell-block-0"] pre',
    );
    const heading = root.querySelector(
      '[data-testid="semantic-shell-block-1"] h1',
    );
    expect(banner?.textContent).toBe("--- a.md ---\n");
    expect(heading?.textContent).toBe("T");
  });

  it("highlights concatenated D files in one shell output block", async () => {
    const stdout = "module a;\nvoid f() {}\nmodule b;\n";
    const root = await mountResult(
      "cat a.d b.d",
      makeResult({ toolResult: { stdout } }),
    );

    const block = root.querySelector('[data-testid="semantic-shell-block-0"]');
    expect(block).not.toBeNull();
    await waitForHighlightedSource(block);
    expect(block?.querySelector("pre")?.textContent).toBe(stdout);
  });

  function expectNoPreview(root: HTMLElement): void {
    expect(
      root.querySelector(
        '[alt="SVG preview"], [title="Show rendered"], [title="Show source"]',
      ),
    ).toBeNull();
  }

  it.each([
    "git show HEAD:x.svg | nl -ba | sed -n 1,20p",
    "git show HEAD:x.svg | nl -ba | head -n 1",
  ])("renders numbering without preview for %s", async (command) => {
    const root = await mountResult(
      command,
      makeResult({ toolResult: { stdout: numberedSvg } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-block-0"]'),
    ).not.toBeNull();
    expect(
      root.querySelector('[data-testid="semantic-shell-line-prefix"]')
        ?.textContent,
    ).toBe("     1\t");
    expectNoPreview(root);
  });

  it("keeps all stdout plain when an accepted plan's anchor appears twice", async () => {
    const stdout = `${numberedSvg}     2\t<!-- done -->\n<!-- done -->\n`;
    const root = await mountResult(
      "cat x.svg | nl -ba && echo '<!-- done -->'",
      makeResult({ toolResult: { stdout } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-output"]'),
    ).toBeNull();
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(stdout);
    expectNoPreview(root);
  });

  it.each([
    [
      "claude",
      "nl -ba x.svg",
      numberedSvg,
      makeResult({
        toolResult: { stdout: numberedSvg, stderr: "boom" },
        isError: true,
      }),
    ],
    [
      "codex",
      "nl -ba x.svg",
      numberedSvg,
      makeResult({
        toolResult: { aggregatedOutput: numberedSvg },
        isError: true,
      }),
    ],
    [
      "opencode",
      opencodeShellExit.command,
      opencodeShellExit.content,
      makeResult(
        { toolResult: opencodeShellExit.toolResult, isError: true },
        opencodeShellExit.content,
      ),
    ],
  ] as const)(
    "preserves %s stdout on an error",
    async (driver, command, stdout, result) => {
      const root = await mountResult(command, result, driver);
      expect(root.querySelector("pre.tool-result.error")?.textContent).toBe(
        stdout,
      );
      if (driver === "claude") expect(root.textContent).toContain("boom");
      expectNoPreview(root);
    },
  );

  it.each(["nl -ba x.md", "head -2 x.md | nl -ba"])(
    "renders numbered markdown as text for %s",
    async (command) => {
      const root = await mountResult(
        command,
        makeResult({
          toolResult: { stdout: "     1\t# Title\n     2\tbody\n" },
        }),
      );
      const block = root.querySelector(
        '[data-testid="semantic-shell-block-0"]',
      );
      expect(
        block?.querySelectorAll('[data-testid="semantic-shell-line-prefix"]'),
      ).toHaveLength(2);
      expect(block?.textContent).toContain("# Title");
      expect(block?.querySelector(".text-content, h1")).toBeNull();
      expectNoPreview(root);
    },
  );

  it.each([
    ["a payload CR before CRLF", "     1\talpha\r\r\n     2\tbeta\n"],
    ["CRLF file rows", "     1\tmodule probe;\r\n     2\tint x;\r\n"],
    [
      "a lone CR and U+2028",
      "     1\talpha\rinner\u2028separator\n     2\tbeta\n",
    ],
  ])("preserves %s after nl highlighting resolves", async (_name, stdout) => {
    const root = await mountResult(
      "nl -ba s.d",
      makeResult({ toolResult: { stdout } }),
    );
    const block = root.querySelector('[data-testid="semantic-shell-block-0"]');
    expect(block).not.toBeNull();
    await waitForHighlightedSource(block);
    expect(block?.querySelector("pre")?.textContent).toBe(stdout);
  });

  it.each(["grep", "rg"])(
    "preserves %s context CRLF after highlighting resolves",
    async (tool) => {
      const stdout = "1-int a;\r\n2:int hit;\r\n--\n5-int c;\r\n6:int hit;\r\n";
      const root = await mountResult(
        `${tool} -n -B1 hit cr.d`,
        makeResult({ toolResult: { stdout } }),
      );
      const block = root.querySelector(
        '[data-testid="semantic-shell-block-0"]',
      );
      expect(block?.querySelector(".search-group-separator")).not.toBeNull();
      await waitForHighlightedSource(block);
      expect(block?.querySelector("pre")?.textContent).toBe(stdout);
    },
  );

  it("renders a malformed separator ending in CR as raw stdout", async () => {
    const stdout = "1:x\n--\r";
    const root = await mountResult(
      "grep -n -B1 x cr.d",
      makeResult({ toolResult: { stdout } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-block-0"]'),
    ).toBeNull();
    expect(root.querySelector(".search-group-separator")).toBeNull();
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(stdout);
  });

  it("preserves an unterminated search row's payload CR after highlighting", async () => {
    const stdout = "1:x\r";
    const root = await mountResult(
      "grep -n -B1 x cr.d",
      makeResult({ toolResult: { stdout } }),
    );
    const block = root.querySelector('[data-testid="semantic-shell-block-0"]');
    expect(block).not.toBeNull();
    await waitForHighlightedSource(block);
    expect(block?.querySelector("pre")?.textContent).toBe(stdout);
  });

  it.each(["cat -n x.svg", "nl -ba x.svg"])(
    "renders direct numbered SVG stdout without a preview for %s",
    async (command) => {
      const root = await mountResult(
        command,
        makeResult({ toolResult: { stdout: numberedSvg } }),
      );
      expect(
        root.querySelector(".tool-result-container pre")?.textContent,
      ).toBe(numberedSvg);
      expectNoPreview(root);
    },
  );

  it("renders sliced numbered SVG rows without a preview", async () => {
    const stdout =
      '     1\t<svg xmlns="http://www.w3.org/2000/svg">\n' +
      '     2\t  <rect width="10" height="10"/>\n' +
      "     3\t</svg>\n";
    const root = await mountResult(
      "nl -ba x.svg | tail | head -3",
      makeResult({ toolResult: { stdout } }),
    );
    const block = root.querySelector('[data-testid="semantic-shell-block-0"]');
    expect(block?.querySelector("pre")?.textContent).toBe(stdout);
    expect(
      block?.querySelectorAll('[data-testid="semantic-shell-line-prefix"]'),
    ).toHaveLength(3);
    expectNoPreview(root);
  });

  it("renders unclassified numbered SVG stdout without a preview", async () => {
    const root = await mountResult(
      "nl -ba x.svg | sort",
      makeResult({ toolResult: { stdout: numberedSvg } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-output"]'),
    ).toBeNull();
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(
      numberedSvg,
    );
    expectNoPreview(root);
  });

  it("offers a preview for verbatim SVG", async () => {
    const root = await mountResult(
      "cat x.svg",
      makeResult({ toolResult: { stdout: svg } }),
    );
    expect(
      root.querySelector('[title="Show source"], [title="Show rendered"]'),
    ).not.toBeNull();
  });

  it("keeps the read renderer for an unnumbered git object", async () => {
    const root = await mountResult(
      "git show HEAD:x.svg",
      makeResult({ toolResult: { stdout: svg } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-read"]'),
    ).not.toBeNull();
  });

  it("offers an SVG preview through generic rendering for a rejected command", async () => {
    const root = await mountResult(
      "cat README.md | rev",
      makeResult({ toolResult: { stdout: svg } }),
    );
    expect(
      root.querySelector('[data-testid="semantic-shell-output"]'),
    ).toBeNull();
    expect(
      root.querySelector('[data-testid="semantic-shell-read"]'),
    ).toBeNull();
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(svg);
    expect(root.querySelector('[title="Show rendered"]')).not.toBeNull();
  });
});

describe("ToolCall Pi read output", () => {
  const roots = ownedRoots();

  it("renders numbered Markdown and copies the original Pi read text", async () => {
    const content = "3. Keep the first item\n4. Keep the second item\n";
    const root = roots.create();
    const result = makeResult({}, [{ type: "text", text: content }]);
    await act(() => {
      roots.render(
        h(
          HighlightGateContext.Provider,
          { value: false },
          h(ToolCall, {
            name: "read",
            driver: "pi",
            toolUseId: result.toolUseId,
            input: { path: "checklist.md" },
            result,
          }),
        ),
        root,
      );
    });
    if (!root.querySelector(".tool-result-container")) {
      await act(() => {
        root.querySelector<HTMLElement>(".tool-result-header")!.click();
      });
    }
    const expanded = root.querySelector(".tool-result-container")!;
    expect(expanded.querySelector("ol")?.getAttribute("start")).toBe("3");
    expect(
      Array.from(
        expanded.querySelectorAll("ol > li"),
        (item) => item.textContent,
      ),
    ).toEqual(["Keep the first item", "Keep the second item"]);

    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    try {
      await act(() => {
        expanded
          .querySelector<HTMLButtonElement>('[title="Show source"]')!
          .click();
      });
      expect(expanded.querySelector("pre")?.textContent).toBe(content);
      await act(() => {
        expanded
          .querySelector<HTMLButtonElement>('[title="Copy to clipboard"]')!
          .click();
      });
      expect(writeText).toHaveBeenCalledExactlyOnceWith(content);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it("shows both the note and image from a successful read", async () => {
    // Pi 1.8.0 read of a 2×2 PNG returns the note and the image together.
    const note = "Read image file [image/png]";
    const data =
      "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAAC0lEQVR42mNgAAEAAAYAAW0oEC8AAAAASUVORK5CYII=";
    const result = makeResult({}, [
      { type: "text", text: note },
      { type: "image", media_type: "image/png", data },
    ]);
    const root = roots.create();
    await act(() => {
      roots.render(
        h(ToolCall, {
          name: "read",
          driver: "pi",
          toolUseId: result.toolUseId,
          input: { path: "fixture.png" },
          result,
        }),
        root,
      );
    });
    if (!root.querySelector(".tool-result-container")) {
      await act(() => {
        root.querySelector<HTMLElement>(".tool-result-header")!.click();
      });
    }
    const expanded = root.querySelector(".tool-result-container");
    expect(expanded?.textContent).toContain(note);
    const images = expanded?.querySelectorAll(".tool-result-images img");
    expect(images).toHaveLength(1);
    expect(images?.[0]?.getAttribute("src")).toBe(
      `data:image/png;base64,${data}`,
    );
  });
});

describe("ToolCall OpenCode read output", () => {
  const roots = ownedRoots();

  it.each([
    {
      start: 4,
      end: 5,
      source: "4: const x = 1;\n5: export { x };",
      numbers: ["4: ", "5: "],
    },
    { start: 1, end: 1, source: "1: [line 1 is an example]", numbers: ["1: "] },
  ])(
    "renders numbered source rows for lines $start-$end alongside an image attachment",
    async ({ start, end, source, numbers }) => {
      const path = "sample.ts";
      const data =
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAAC0lEQVR42mNgAAEAAAYAAW0oEC8AAAAASUVORK5CYII=";
      const result = makeResult({}, [
        {
          type: "text",
          text: `Read file ${path}, lines ${start}-${end}\n${source}`,
        },
        { type: "image", media_type: "image/png", data },
      ]);
      const root = roots.create();
      await act(() => {
        roots.render(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read",
              driver: "opencode",
              toolUseId: result.toolUseId,
              input: { path, offset: start, limit: end - start + 1 },
              result,
            }),
          ),
          root,
        );
      });
      if (!root.querySelector(".tool-result-container")) {
        await act(() => {
          root.querySelector<HTMLElement>(".tool-result-header")!.click();
        });
      }

      const output = root.querySelector(".tool-result-container pre");
      expect(output?.textContent).toBe(source);
      expect(
        Array.from(
          output!.querySelectorAll(".line-number"),
          (line) => line.textContent,
        ),
      ).toEqual(numbers);
      expect(
        root.querySelector(".tool-result-images img")?.getAttribute("src"),
      ).toBe(`data:image/png;base64,${data}`);
    },
  );

  it.each([
    {
      noticeKind: "past-EOF",
      offset: 40,
      notice:
        "Read file sample.ts, lines 3-3 (offset 40 is past the end; the file has 3 lines)",
      source: "3: const tail = true;",
      content: "const tail = true;",
      footer: false,
    },
    {
      noticeKind: "pagination",
      offset: 0,
      notice: "[Output truncated. Continue reading with offset: 2]",
      source: "1: const head = true;\n",
      content: "const head = true;\n",
      footer: true,
    },
  ])(
    "shows the native $noticeKind notice outside the highlighted and copied source",
    async ({ offset, notice, source, content, footer }) => {
      const path = "sample.ts";
      const result = makeResult(
        {},
        footer
          ? `Read file ${path}, lines 1-1\n${source}${notice}`
          : `${notice}\n${source}`,
      );
      const root = roots.create();
      await act(() => {
        roots.render(
          h(ToolCall, {
            name: "read",
            driver: "opencode",
            toolUseId: result.toolUseId,
            input: { path, offset, limit: 1 },
            result,
          }),
          root,
        );
      });
      if (!root.querySelector(".tool-result-container")) {
        await act(() => {
          root.querySelector<HTMLElement>(".tool-result-header")!.click();
        });
      }
      const expanded = root.querySelector(".tool-result-container")!;
      expect(expanded.textContent).toContain(notice);
      await actPoll({
        description: "highlighted OpenCode read output",
        ready: () =>
          expanded.querySelector("pre span[style*='color']") !== null,
      });
      expect(expanded.querySelector("pre")?.textContent).toBe(source);

      const writeText = vi.fn().mockResolvedValue(undefined);
      vi.stubGlobal("navigator", { clipboard: { writeText } });
      try {
        await act(() => {
          expanded
            .querySelector<HTMLButtonElement>('[title="Copy to clipboard"]')!
            .click();
        });
        expect(writeText).toHaveBeenCalledExactlyOnceWith(content);
      } finally {
        vi.unstubAllGlobals();
      }
    },
  );
});

describe("ToolCall Copilot view output", () => {
  const roots = ownedRoots();

  it("preserves mixed line endings in highlighted numbered TypeScript", async () => {
    const content = "1. const a = 1;\r\n2. const b =\r 2;\n3. const c = 3;\r";
    const result = makeResult({}, content);
    const root = roots.create();
    await act(() => {
      roots.render(
        h(ToolCall, {
          name: "view",
          driver: "copilot",
          toolUseId: result.toolUseId,
          input: { path: "example.ts" },
          result,
        }),
        root,
      );
    });
    if (!root.querySelector("pre.tool-result")) {
      await act(() => {
        root.querySelector<HTMLElement>(".tool-result-header")!.click();
      });
    }
    await actPoll({
      description: "highlighted Copilot view output",
      ready: () =>
        root.querySelector("pre.tool-result span[style*='color']") !== null,
    });
    expect(root.querySelector("pre.tool-result")?.textContent).toBe(content);
  });
});

describe("ToolCall asynchronous shell source tree", () => {
  warmHighlighting(
    "bash",
    "python",
    "markdown",
    "d",
    "diff",
    "xml",
    "text",
    "sql",
  );
  const roots = ownedRoots();

  function joinStructuredHighlight(root: HTMLElement) {
    return actPoll(
      stepAfterReady({
        description: "structured shell source",
        ready: () =>
          root.querySelector('[data-testid="source-tree-input"]') !== null,
      }),
    );
  }

  function mountedShellInput(root: HTMLDivElement, command: string): void {
    roots.render(
      h(ToolCall, {
        name: "Bash",
        driver: "claude",
        toolUseId: "tool-mounted-shell",
        input: { command },
        result: undefined,
      }),
      root,
    );
  }

  it("keeps uncached commands raw and highlighted while parsing", async () => {
    const command = "printf pending-shell-source-tree";
    const pending = deferred<ParseResult>();
    const load = vi
      .spyOn(shellParser, "loadParsedShellDocument")
      .mockReturnValue(pending.promise);
    const root = roots.create();

    mountedShellInput(root, command);
    expect(load).toHaveBeenCalledWith(command);
    expect(root.querySelector('[data-testid="source-tree-input"]')).toBeNull();
    expect(root.querySelector(".write-content")?.textContent).toContain(
      command,
    );

    await waitForHighlightedSource(root.querySelector(".write-content"));
    await act(async () => {
      pending.resolve(successfulParse(command));
      await analyzeEmbedded(toolProgram("bash"), command);
    });
    await joinStructuredHighlight(root);
    load.mockRestore();
  });

  it("switches from raw fallback to a structured tree after parsing", async () => {
    const command = "python3 -c 'print(ready)'";
    const root = roots.create();

    mountedShellInput(root, command);
    expect(root.querySelector(".write-content")).not.toBeNull();
    expect(root.querySelector('[data-testid="source-tree-input"]')).toBeNull();

    await joinShellInput(command);
    expect(
      root.querySelector('[data-testid="source-tree-input"]'),
    ).not.toBeNull();
  });

  it("keeps typed parser failures usable as raw command text", async () => {
    const command = "cat <<EOF\nunclosed";
    const root = roots.create();

    mountedShellInput(root, command);
    await joinShellInput(command);
    expect(root.querySelector('[data-testid="source-tree-input"]')).toBeNull();
    expect(root.querySelector(".write-content")?.textContent).toContain(
      command,
    );
  });

  it("renders a settled-cache remount as structured on its first render", async () => {
    const command = "python3 -c 'print(cache-hit)'";
    const load = vi.spyOn(shellParser, "loadParsedShellDocument");

    const root = roots.create();
    mountedShellInput(root, command);
    await joinShellInput(command);
    expect(
      root.querySelector('[data-testid="source-tree-input"]'),
    ).not.toBeNull();

    void act(() => {
      roots.render(null, root);
      mountedShellInput(root, command);
      expect(load).toHaveBeenCalledTimes(1);
      expect(
        root.querySelector('[data-testid="source-tree-input"]'),
      ).not.toBeNull();
    });
    await joinStructuredHighlight(root);
  });

  it.each(["in order", "out of order"] as const)(
    "renders the newest completed command when parses finish %s",
    async (order) => {
      const first = `printf 'first ${order}'`;
      const second = `printf 'second ${order}'`;
      const firstPending = deferred<ParseResult>();
      const secondPending = deferred<ParseResult>();
      const load = vi
        .spyOn(shellParser, "loadParsedShellDocument")
        .mockImplementation((command) =>
          command === first ? firstPending.promise : secondPending.promise,
        );
      const root = roots.create();

      const show = (command: string) => {
        roots.render(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "Bash",
              driver: "claude",
              toolUseId: "tool-ordered-shell",
              input: { command },
            }),
          ),
          root,
        );
      };

      const complete = async (
        command: string,
        pending: typeof firstPending,
      ) => {
        await act(async () => {
          pending.resolve(successfulParse(command));
          await analyzeEmbedded(toolProgram("bash"), command);
        });
      };
      const rendered = () =>
        root.querySelector('[data-testid="source-tree-input"]')?.textContent;
      const waitForCommand = (command: string) =>
        actPoll({
          description: `structured shell source for ${command}`,
          ready: () => rendered()?.includes(command) === true,
        });

      try {
        show(first);
        if (order === "in order") {
          show(second);
          await complete(first, firstPending);
          await waitForCommand(first);
          await actStep(() => {
            secondPending.resolve(successfulParse(second));
          });
          await waitForCommand(second);
        } else {
          await complete(second, secondPending);
          show(second);
          expect(rendered()).toContain(second);
          await complete(first, firstPending);
          expect(rendered()).toContain(second);
        }
        expect(root.textContent).not.toContain(first);
      } finally {
        firstPending.resolve(successfulParse(first));
        secondPending.resolve(successfulParse(second));
        load.mockRestore();
      }
    },
  );

  it.each([
    ["cat > README.md <<EOF\n# Title\nEOF", "semantic-shell-write"],
    ["python - <<'PY'\nprint(\"hi\")\nPY", "semantic-shell-script"],
    ["zsh -lc 'cat README.md'", "semantic-shell-wrapper-input"],
    ["python3 -c 'print(1)'", null],
  ] as const)(
    "renders ready source tree selectors for %j",
    async (command, selector) => {
      const root = roots.create();
      await analyzeEmbedded(toolProgram("bash"), command);
      mountedShellInput(root, command);
      await joinStructuredHighlight(root);
      expect(
        root.querySelector('[data-testid="source-tree-input"]'),
      ).not.toBeNull();
      if (selector === null) {
        expect(
          root.querySelector('[data-testid="semantic-shell-script"]'),
        ).toBeNull();
      } else {
        expect(
          root.querySelector(`[data-testid="${selector}"]`),
        ).not.toBeNull();
      }
    },
  );

  it("highlights a projected inline jq program", async () => {
    const command = "jq -r '.a' f";
    const root = roots.create();
    await analyzeEmbedded(toolProgram("bash"), command);
    mountedShellInput(root, command);
    await actPoll({
      description: "inline jq tokens",
      ready: () =>
        root.querySelector(
          '[data-testid="source-projected-inline"] span[style*="color"]',
        ) !== null,
    });
    expect(
      root.querySelector('[data-testid="source-projected-inline"]')
        ?.textContent,
    ).toBe(".a");
  });

  it("highlights stdin SQL in a semantic shell script", async () => {
    const command = "sqlite3 db <<'EOF'\nSELECT 1;\nEOF";
    const root = roots.create();
    await analyzeEmbedded(toolProgram("bash"), command);
    mountedShellInput(root, command);
    await actPoll({
      description: "SQL heredoc tokens",
      ready: () =>
        Array.from(
          root.querySelectorAll(
            '[data-testid="semantic-shell-script"] pre span[style*="color"]',
          ),
        ).some((span) => span.textContent === "SELECT"),
    });
  });
  it("renders CRLF heredoc prefix, rich body, and suffix as separate blocks", async () => {
    const command = "python3 - <<EOF\r\nprint(1)\r\nEOF";
    const raw = renderToString(
      h(ToolCall, {
        name: "Bash",
        driver: "claude",
        toolUseId: "tool-crlf-raw",
        input: { command },
        result: undefined,
      }),
    );
    expect(raw).toContain("print(1)\r\nEOF");

    const root = roots.create();
    await analyzeEmbedded(toolProgram("bash"), command);
    roots.render(
      h(ToolCall, {
        name: "Bash",
        driver: "claude",
        toolUseId: "tool-crlf-ready",
        input: { command },
        result: undefined,
      }),
      root,
    );
    await joinStructuredHighlight(root);
    const blocks = root.querySelectorAll("pre.write-content.source-tree-block");
    expect(blocks).toHaveLength(3);
    expect(blocks[0]?.textContent).toContain("python3 - <<EOF");
    expect(blocks[1]?.textContent).toBe("print(1)\r\n");
    expect(blocks[2]?.textContent).toBe("EOF");
  });

  it("preserves mixed line endings and escaped quotes in highlighted Bash input", async () => {
    // The backslash keeps the bare CR inside the parser's quoted word.
    const command =
      'python3 -c "print(\\"first\\")\r\nprint(\\"second\\")\nprint(\\\r\\"third\\")"';
    const root = roots.create();
    await analyzeEmbedded(toolProgram("bash"), command);
    mountedShellInput(root, command);
    expect(
      root.querySelector('[data-testid="source-projected-inline"]'),
    ).not.toBeNull();
    await actPoll({
      description: "decoded Python strings projected across the CRLF",
      ready: () => {
        const spans = root.querySelectorAll(
          '[data-testid="source-projected-inline"] span[style*="color"]',
        );
        const renderedStrings = Array.from(spans, (span) => span.textContent);
        return (
          renderedStrings.includes('\\"first\\"') &&
          renderedStrings.includes('\\"second\\"')
        );
      },
    });
    const blocks = root.querySelectorAll("pre.write-content.source-tree-block");
    expect(Array.from(blocks, (block) => block.textContent).join("")).toBe(
      command,
    );
  });

  it.each([
    ["alone", ""],
    ["with a valid sibling", " && python3 -c 'print(1)'"],
  ])(
    "keeps a nested dynamic payload %s on mount and remount",
    async (_label, suffix) => {
      const payload = 'zsh -lc "cat $HOME/README.md"';
      const command = `bash -c '${payload}'${suffix}`;
      const root = roots.create();
      const load = vi.spyOn(shellParser, "loadParsedShellDocument");
      const expectedPieces = [["bash", payload]];
      if (suffix) expectedPieces.push(["python", "print(1)"]);

      const expectSourceTree = () => {
        const tree = root.querySelector('[data-testid="source-tree-input"]');
        expect(tree?.querySelector("pre.source-tree-block")?.textContent).toBe(
          command,
        );
        const projected = root.querySelectorAll(
          '[data-testid="source-projected-inline"]',
        );
        expect(
          Array.from(projected, (piece) => [
            piece.getAttribute("data-language"),
            piece.textContent,
          ]),
        ).toEqual(expectedPieces);
      };

      mountedShellInput(root, command);
      await joinShellInput(command);
      expectSourceTree();
      expect(load).toHaveBeenCalledWith(command);
      const initialLoads = load.mock.calls.length;

      void act(() => {
        roots.render(null, root);
        mountedShellInput(root, command);
        expectSourceTree();
      });
      await joinStructuredHighlight(root);
      expect(load).toHaveBeenCalledTimes(initialLoads);
    },
  );
});

function renderClaudeToolInput(
  name: string,
  input: Record<string, unknown>,
  result?: ToolResult,
): string {
  return renderToString(
    h(ToolCall, {
      name,
      driver: "claude",
      toolUseId: "tool-1",
      input,
      result,
    }),
  );
}

describe("Claude task identity rendering", () => {
  function renderTask(
    name: string,
    input: Record<string, unknown>,
    result?: ToolResult,
  ) {
    const root = document.createElement("div");
    root.innerHTML = renderClaudeToolInput(name, input, result);
    return root;
  }

  it("shows a TaskCreate subject in the header without drawing an input band", () => {
    const root = renderTask("TaskCreate", { subject: "Inspect startup" });
    expect(root.querySelector(".tool-header")?.textContent).toContain(
      "Inspect startup",
    );
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it("labels the TaskCreate active form field", () => {
    const root = renderTask("TaskCreate", {
      subject: "Inspect startup",
      activeForm: "Inspecting startup",
    });
    expect(fieldLabels(root)).toContain("activeForm:");
  });

  it("shows TaskCreate details without repeating the task identity", () => {
    const result: ToolResult = {
      toolUseId: "tool-1",
      content: "",
      isError: false,
      toolResult: { task: { id: "1", subject: "Inspect startup" } },
    };
    const root = renderTask(
      "TaskCreate",
      {
        subject: "Inspect startup",
        description: "Find the server initialization",
        activeForm: "Inspecting startup",
      },
      result,
    );
    const header = root.querySelector(".tool-header");
    expect(header?.textContent).toContain("#1");
    expect(header?.textContent).toContain("Inspect startup");
    const body = root.querySelector(".tool-input-formatted")!;
    expect(body.textContent).toContain("Find the server initialization");
    expect(body.textContent).toContain("Inspecting startup");
    expect(body.textContent).not.toContain("#1");
    expect(body.textContent).not.toContain("Inspect startup");
  });

  it("shows TaskUpdate identity in the header without drawing an input band", () => {
    const root = renderTask("TaskUpdate", {
      taskId: "1",
      status: "in_progress",
    });
    expect(root.querySelector(".tool-header")?.textContent).toContain("#1");
    expect(root.querySelector(".tool-header")?.textContent).toContain(
      "in_progress",
    );
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it("keeps TaskUpdate details and extra fields in the input band", () => {
    const root = renderTask("TaskUpdate", {
      taskId: "1",
      status: "completed",
      subject: "New subject",
      description: "Revised description",
      activeForm: "Updating task",
      owner: "alice",
    });
    const body = root.querySelector(".tool-input-formatted")!;
    expect(body.textContent).toContain("New subject");
    expect(body.textContent).toContain("Revised description");
    expect(body.textContent).toContain("Updating task");
    expect(body.textContent).toContain("owner: alice");
    expect(body.textContent).not.toContain("#1");
    expect(body.querySelector(".todo-status")).toBeNull();
  });
});

describe("claude/TaskList result rendering", () => {
  it("renders one todo-item per task with correct status classes", () => {
    const result: ToolResult = {
      toolUseId: "tool-1",
      content: "",
      isError: false,
      toolResult: {
        tasks: [
          { id: "1", subject: "Alpha", status: "pending" },
          { id: "2", subject: "Beta", status: "in_progress" },
          { id: "3", subject: "Gamma", status: "completed" },
        ],
      },
    };
    const html = renderClaudeToolInput("TaskList", {}, result);
    const todoItemCount = (html.match(/class="todo-item/g) ?? []).length;
    expect(todoItemCount).toBe(3);
    expect(html).toContain("todo-pending");
    expect(html).toContain("todo-in_progress");
    expect(html).toContain("todo-completed");
    expect(html).toContain("Alpha");
    expect(html).toContain("Beta");
    expect(html).toContain("Gamma");
  });
});

describe("claude/TaskGet result rendering", () => {
  it("renders task as todo-item with description when task is present", () => {
    const result: ToolResult = {
      toolUseId: "tool-1",
      content: "",
      isError: false,
      toolResult: {
        task: {
          id: "5",
          subject: "My Task",
          description: "Do the thing",
          status: "in_progress",
        },
      },
    };
    const html = renderClaudeToolInput("TaskGet", { taskId: "5" }, result);
    expect(html).toContain("todo-item");
    expect(html).toContain("My Task");
    expect(html).toContain("Do the thing");
  });

  it("falls back to generic rendering when task is null", () => {
    const result: ToolResult = {
      toolUseId: "tool-1",
      content: "",
      isError: false,
      toolResult: { task: null },
    };
    const html = renderClaudeToolInput("TaskGet", { taskId: "5" }, result);
    expect(html).not.toContain("todo-item");
  });
});

describe("Antigravity native tool views", () => {
  const roots = ownedRoots();
  const agyTools = [
    "update_steps",
    "ask_question",
    "invoke_subagent",
    "send_message",
    "manage_task",
    "manage_subagents",
    "schedule",
    "generate_image",
    "define_subagent",
  ] as const;

  const expandedResultTools = new Set([
    "invoke_subagent",
    "generate_image",
    "manage_subagents",
  ]);

  function renderTool(
    name: string,
    input: Record<string, unknown> = toolInputFixtures[`agy/${name}`]!.sample,
    result?: ToolResult,
  ) {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      h(ToolCall, {
        name,
        driver: "agy",
        toolUseId: "agy-tool",
        input,
        result,
      }),
    );
    return root;
  }

  function subtitleTags(root: Element): string[] {
    return Array.from(root.querySelectorAll(".tool-subtitle-tag")).map(
      (el) => el.textContent,
    );
  }

  function subtitleTexts(root: Element): string[] {
    return Array.from(root.querySelectorAll(".tool-subtitle")).map(
      (el) => el.textContent,
    );
  }

  it("renders all five step statuses and preserves TodoWrite markup", () => {
    const statuses = [
      {
        status: "pending",
        css: "pending",
        label: "Pending",
        asset: todoPendingIcon,
      },
      {
        status: "in_progress",
        css: "in_progress",
        label: "In progress",
        asset: play14Icon,
      },
      {
        status: "done",
        css: "completed",
        label: "Completed",
        asset: check14Icon,
      },
      {
        status: "skipped",
        css: "skipped",
        label: "Skipped",
        asset: todoSkippedIcon,
      },
      { status: "failed", css: "failed", label: "Failed", asset: close14Icon },
    ];
    const root = renderTool("update_steps", {
      steps: statuses.map(({ status }) => ({ title: status, status })),
    });
    const items = root.querySelectorAll(".todo-list > div > .todo-item");
    expect(items).toHaveLength(5);
    statuses.forEach(({ status, css, label, asset }, i) => {
      expect(items[i]?.classList.contains(`todo-${css}`)).toBe(true);
      const icon = items[i]?.querySelector(
        `.todo-status.todo-${css} [role="img"]`,
      );
      expect(icon?.getAttribute("aria-label")).toBe(label);
      const expected = document.createElement("template");
      expected.innerHTML = asset.trim();
      expect(icon?.innerHTML).toBe(expected.innerHTML);
      expect(items[i]?.querySelector(".todo-content")?.textContent).toBe(
        status,
      );
    });

    const todoRoot = document.createElement("div");
    todoRoot.innerHTML = renderToString(
      h(ToolCall, {
        name: "TodoWrite",
        driver: "claude",
        toolUseId: "claude-todo",
        input: {
          todos: [
            { content: "One", status: "pending" },
            { content: "Two", status: "in_progress" },
            { content: "Three", status: "completed" },
          ],
        },
      }),
    );
    const todoItems = todoRoot.querySelectorAll(
      ".todo-list > div > .todo-item",
    );
    expect(todoItems).toHaveLength(3);
    expect(
      Array.from(todoItems).map((el) => ({
        cls: el.className,
        label: el
          .querySelector('.todo-status [role="img"]')
          ?.getAttribute("aria-label"),
        content: el.querySelector(".todo-content")?.textContent,
      })),
    ).toEqual([
      { cls: "todo-item todo-pending", label: "Pending", content: "One" },
      {
        cls: "todo-item todo-in_progress",
        label: "In progress",
        content: "Two",
      },
      { cls: "todo-item todo-completed", label: "Completed", content: "Three" },
    ]);
  });

  it("renders single-select ask_question without multi-hint or subtitle", () => {
    const root = renderTool("ask_question", {
      questions: [
        {
          question: "Pick one",
          options: ["Alpha", "Beta"],
          is_multi_select: false,
        },
      ],
    });
    expect(root.querySelectorAll(".ask-question")).toHaveLength(1);
    expect(
      Array.from(root.querySelectorAll(".ask-option-label")).map(
        (el) => el.textContent,
      ),
    ).toEqual(["Alpha", "Beta"]);
    expect(root.querySelector(".ask-multi-hint")).toBeNull();
    expect(subtitleTexts(root)).toEqual([]);
    expect(fieldRows(root, "is_multi_select")).toHaveLength(0);
  });

  it("renders multi-question ask_question with count subtitle and scoped multi-hint", () => {
    const root = renderTool("ask_question", {
      questions: [
        {
          question: "First question",
          options: ["One", "Two"],
        },
        {
          question: "Second question",
          options: ["Red", "Blue"],
          is_multi_select: true,
        },
      ],
    });
    expect(subtitleTexts(root)).toEqual(["2 questions"]);
    const questions = root.querySelectorAll(".ask-question");
    expect(questions).toHaveLength(2);
    expect(questions[0]?.querySelector(".ask-multi-hint")).toBeNull();
    expect(questions[1]?.querySelector(".ask-multi-hint")?.textContent).toBe(
      "Multiple selections allowed",
    );
  });

  it("scopes skipped and failed todo styles to step glyphs, not Claude task fallbacks", () => {
    const root = roots.create();
    const stylesheet = document.createElement("style");
    stylesheet.textContent = styles.replace(/^@import .*;$/gm, "");
    root.appendChild(stylesheet);

    const agyBox = document.createElement("div");
    agyBox.innerHTML = renderToString(
      h(ToolCall, {
        name: "update_steps",
        driver: "agy",
        toolUseId: "agy-steps",
        input: {
          steps: [
            { title: "Skipped step", status: "skipped" },
            { title: "Failed step", status: "failed" },
          ],
        },
      }),
    );
    const claudeBox = document.createElement("div");
    claudeBox.innerHTML = renderToString(
      h(ToolCall, {
        name: "TaskList",
        driver: "claude",
        toolUseId: "claude-tasks",
        input: {},
        result: {
          toolUseId: "claude-tasks",
          content: "",
          isError: false,
          toolResult: {
            tasks: [
              { id: "1", subject: "Claude skipped", status: "skipped" },
              { id: "2", subject: "Claude failed", status: "failed" },
              {
                id: "3",
                subject: "Claude injected skipped",
                status: "skipped todo-status",
              },
              {
                id: "4",
                subject: "Claude injected failed",
                status: "failed todo-status",
              },
            ],
          },
        },
      }),
    );
    root.append(agyBox, claudeBox);

    expect(
      getComputedStyle(agyBox.querySelector(".todo-status.todo-failed")!).color,
    ).toBe("var(--error)");
    expect(
      getComputedStyle(agyBox.querySelector(".todo-status.todo-skipped")!)
        .color,
    ).toBe("var(--text-dim)");
    expect(
      getComputedStyle(
        agyBox.querySelector(".todo-status.todo-skipped + .todo-content")!,
      ).color,
    ).toBe("var(--text-dim)");

    const claudeRows = Array.from(claudeBox.querySelectorAll(".todo-item"));
    expect(claudeRows).toHaveLength(4);
    for (const row of claudeRows) {
      expect(getComputedStyle(row).color).not.toBe("var(--error)");
      expect(getComputedStyle(row).color).not.toBe("var(--text-dim)");
      expect(
        getComputedStyle(row.querySelector(".todo-status")!).color,
      ).not.toBe("var(--error)");
      expect(
        getComputedStyle(row.querySelector(".todo-status")!).color,
      ).not.toBe("var(--text-dim)");
      expect(
        getComputedStyle(row.querySelector(".todo-content")!).color,
      ).not.toBe("var(--text-dim)");
    }
  });

  it("shows a read-only question before any result arrives and stays out of isAskBlock", () => {
    const root = renderTool("ask_question");
    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    expect(
      root.querySelector(".ask-question .ask-option-label")?.textContent,
    ).toBe("Sample blue");
    const agyBlock: Block = {
      type: "tool_use",
      itemId: "agy-ask",
      text: "",
      name: "ask_question",
      driver: "agy",
      input: toolInputFixtures["agy/ask_question"]!.sample,
      completed: false,
      creationOrder: 0,
    };
    expect(isAskBlock(agyBlock)).toBe(false);
    expect(readAskUserQuestion(agyBlock)).toBeUndefined();
  });

  it("shows non-default invoke_subagent workspace tags and consumes inherit silently", () => {
    const minimal = renderTool("invoke_subagent", {
      TypeName: "research",
      Role: "Codebase Researcher",
      Prompt: "Inspect the module",
    });
    expect(subtitleTags(minimal)).toEqual(["research"]);
    expect(subtitleTexts(minimal)).toEqual(["Codebase Researcher"]);

    const withOptions = renderTool("invoke_subagent", {
      TypeName: "research",
      Role: "Codebase Researcher",
      Prompt: "Inspect the module",
      Workspace: "share",
      Model: "pro",
    });
    expect(subtitleTags(withOptions)).toEqual([
      "research",
      "share workspace",
      "model pro",
    ]);
    expect(subtitleTexts(withOptions)).toEqual(["Codebase Researcher"]);

    const inheritWs = renderTool("invoke_subagent", {
      TypeName: "research",
      Role: "Codebase Researcher",
      Prompt: "Inspect the module",
      Workspace: "inherit",
    });
    expect(subtitleTags(inheritWs)).toEqual(["research"]);
    expect(inheritWs.querySelector(".markdown")?.textContent).toContain(
      "Inspect the module",
    );
    expect(fieldLabels(inheritWs)).toEqual([]);

    const branchWs = renderTool("invoke_subagent", {
      TypeName: "research",
      Role: "Codebase Researcher",
      Prompt: "Inspect the module",
      Workspace: "branch",
    });
    expect(subtitleTags(branchWs)).toEqual(["research", "branch workspace"]);
    expect(fieldLabels(branchWs)).toEqual([]);
  });

  it("renders send_message recipient in subtitle and message in body", () => {
    const root = renderTool("send_message", {
      Recipient: "worker-1",
      Message: "Please run the checks",
    });
    expect(subtitleTexts(root)).toEqual([" → worker-1"]);
    expect(root.querySelector(".tool-input-formatted")?.textContent).toContain(
      "Please run the checks",
    );
  });

  it("renders all four manage_task actions with data-dependent expansion", () => {
    const list = renderTool("manage_task", { Action: "list" });
    expect(subtitleTags(list)).toEqual(["list"]);
    expect(subtitleTexts(list)).toEqual([]);
    expect(
      list.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(list.querySelector("pre.write-content")).toBeNull();

    for (const action of ["status", "kill"] as const) {
      const collapsed = renderTool("manage_task", {
        Action: action,
        TaskId: "sample-conv/task-1",
      });
      expect(subtitleTags(collapsed)).toEqual([action]);
      expect(subtitleTexts(collapsed)).toEqual(["sample-conv/task-1"]);
      expect(
        collapsed.querySelector(".tool-header")?.getAttribute("aria-expanded"),
      ).toBe("false");
      expect(collapsed.querySelector("pre.write-content")).toBeNull();
    }

    const expanded = renderTool("manage_task");
    expect(subtitleTags(expanded)).toEqual(["send_input"]);
    expect(subtitleTexts(expanded)).toEqual(["sample-conv/task-1"]);
    expect(
      expanded.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    expect(expanded.querySelector("pre.write-content")?.textContent).toBe(
      "sample input\n",
    );
  });

  it("opens manage_subagents only when there is an extra field", () => {
    for (const action of ["list", "kill_all"] as const) {
      const root = renderTool("manage_subagents", { Action: action });
      expect(subtitleTags(root)).toEqual([action]);
      expect(subtitleTexts(root)).toEqual([]);
      expect(
        root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
      ).toBe("false");
    }

    const kill = renderTool("manage_subagents", {
      Action: "kill",
      ConversationIds: ["conv-1", "conv-2"],
      extra: "body sentinel",
    });
    expect(subtitleTags(kill)).toEqual(["kill"]);
    expect(subtitleTexts(kill)).toEqual(["conv-1, conv-2"]);
    expect(
      kill.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("true");
    expect(kill.querySelector(".tool-input-formatted")?.textContent).toContain(
      "body sentinel",
    );
  });

  it("renders schedule timer, cron, and default TimerCondition", () => {
    const timer = renderTool("schedule", {
      Prompt: "Check build",
      DurationSeconds: 60,
      TimerCondition: "any",
    });
    expect(subtitleTags(timer)).toEqual(["60s", "cancel on any"]);
    expect(timer.querySelector(".tool-input-formatted")?.textContent).toContain(
      "Check build",
    );

    const cron = renderTool("schedule", {
      Prompt: "Poll status",
      CronExpression: "*/5 * * * *",
      MaxIterations: 3,
      IsDaemon: true,
      ExactTiming: true,
    });
    expect(subtitleTexts(cron)).toEqual(["*/5 * * * *"]);
    expect(subtitleTags(cron)).toEqual(["max 3", "daemon", "exact"]);

    const neverCond = renderTool("schedule", {
      Prompt: "Wait silently",
      DurationSeconds: 30,
      TimerCondition: "never",
    });
    expect(subtitleTags(neverCond)).toEqual(["30s"]);
    const genericRows = Array.from(
      neverCond.querySelectorAll(".tool-input-field"),
    ).map((el) => el.textContent.trim());
    expect(genericRows).toEqual([]);
  });

  it("renders generate_image with and without optional fields and default ratio", () => {
    const minimal = renderTool("generate_image", {
      Prompt: "A geometric icon",
      ImageName: "icon",
    });
    expect(subtitleTexts(minimal)).toEqual(["icon"]);
    expect(subtitleTags(minimal)).toEqual([]);
    expect(minimal.querySelectorAll(".tool-input-field")).toHaveLength(0);

    const full = renderTool("generate_image", {
      Prompt: "A landscape",
      ImageName: "hero",
      ImagePaths: ["/tmp/ref-a.png", "/tmp/ref-b.png"],
      AspectRatio: "16:9",
    });
    expect(subtitleTexts(full)).toEqual(["hero"]);
    expect(subtitleTags(full)).toEqual(["16:9"]);
    const pathWraps = full.querySelectorAll(
      ".tool-input-field .tool-path-wrap",
    );
    expect(pathWraps).toHaveLength(2);
    expect(
      Array.from(pathWraps).map(
        (el) => el.querySelector(".tool-subtitle-path")?.textContent,
      ),
    ).toEqual(["/tmp/ref-a.png", "/tmp/ref-b.png"]);

    const defaultRatio = renderTool("generate_image", {
      Prompt: "A square icon",
      ImageName: "square",
      AspectRatio: "1:1",
    });
    expect(subtitleTags(defaultRatio)).toEqual([]);
    const genericRows = Array.from(
      defaultRatio.querySelectorAll(".tool-input-field"),
    ).map((el) => el.textContent.trim());
    expect(genericRows).toContain("AspectRatio: 1:1");
  });

  it("renders define_subagent flag tags and opens its system prompt by default", () => {
    const input = toolInputFixtures["agy/define_subagent"]!.sample;
    const root = roots.create();
    roots.render(
      h(ToolCall, {
        name: "define_subagent",
        driver: "agy",
        toolUseId: "agy-define",
        input,
      }),
      root,
    );
    const header = root.querySelector<HTMLElement>(".tool-header")!;
    expect(subtitleTags(root)).toEqual([
      "sample-agent",
      "write",
      "MCP",
      "subagents",
    ]);
    expect(subtitleTexts(root)).toEqual(["Sample description"]);
    expect(header.getAttribute("aria-expanded")).toBe("true");
    expect(root.querySelector(".tool-input-formatted")?.textContent).toContain(
      "Sample system prompt",
    );
  });

  describe.each(agyTools)("result visibility for agy/%s", (name) => {
    it("omits the result drawer for an empty success", () => {
      const root = renderTool(name, undefined, {
        toolUseId: "agy-tool",
        content: "",
        isError: false,
      });
      expect(root.querySelector('[data-testid="tool-result"]')).toBeNull();
      expect(root.firstElementChild?.classList.contains("tool-error")).toBe(
        false,
      );
    });

    it("marks the tool as failed and opens the error result", () => {
      const content = 'recipient "x" not found';
      const root = renderTool(name, undefined, {
        toolUseId: "agy-tool",
        content,
        isError: true,
      });
      expect(root.firstElementChild?.classList.contains("tool-error")).toBe(
        true,
      );
      expect(
        root.querySelector('[data-testid="tool-result"] .tool-result-container')
          ?.textContent,
      ).toContain(content);
    });

    it("applies default result expansion for a non-empty success", () => {
      const root = renderTool(name, undefined, {
        toolUseId: "agy-tool",
        content: "ok",
        isError: false,
      });
      const resultSection = root.querySelector('[data-testid="tool-result"]');
      expect(resultSection).not.toBeNull();
      const container = resultSection?.querySelector(".tool-result-container");
      if (expandedResultTools.has(name)) {
        expect(container?.textContent).toContain("ok");
      } else {
        const header = resultSection?.querySelector(".tool-result-header");
        expect(header?.textContent).toBe("Result");
        expect(header?.querySelector(".disclosure-icon")?.innerHTML).toBe(
          disclosureClosed.trim(),
        );
        expect(container).toBeNull();
      }
    });
  });
});

describe("MCP tool headers", () => {
  function renderMcpTool(toolServer: string): string {
    return renderToString(
      h(ToolCall, {
        name: "search_fetch",
        driver: "claude",
        toolServer,
        toolUseId: "mcp-1",
        input: { query: "x" },
      }),
    );
  }

  it("names the MCP server a tool comes from", () => {
    expect(renderMcpTool("kagi")).toContain(
      '<span title="MCP server kagi" class="tool-server">kagi</span>',
    );
  });

  it("marks CyDo's own tools with its logo instead", () => {
    const html = renderMcpTool("cydo");
    expect(html).not.toContain("tool-server");
    expect(html).toContain("cydo-tool-logo");
  });
});

describe("CreateTask", () => {
  const roots = ownedRoots();

  const tasks = new Map([
    ["7", makeTaskState(7, false, false, "Widget repair")],
  ]);

  function createTask(result?: ToolResult) {
    return withTaskLinks(
      h(ToolCall, {
        name: "CreateTask",
        toolServer: "cydo",
        toolUseId: "create",
        input: {
          title: "Fix the widget",
          prompt: "Inspect the widget",
          entry_point: "requested entry point",
          start: true,
        },
        result,
      }),
      { tasks },
    );
  }

  function render(result?: ToolResult) {
    const container = document.createElement("div");
    container.innerHTML = renderToString(createTask(result));
    return container;
  }

  const createdTask: ToolResult = {
    toolUseId: "create",
    content: "",
    toolResult: {
      tid: 7,
      workspace: "local",
      project_path: "/project",
      entry_point: "agentic",
      status: "draft",
    },
  };

  const chipSelector =
    '.tool-header a.task-link-chip[data-testid="cydo-create-task-open"]';

  it("shows the created task identity in the chip and omits the requested title from the subtitle", () => {
    const container = render(createdTask);
    const link = container.querySelector(chipSelector);
    expect(link?.querySelector(".task-link-title")?.textContent).toBe(
      "Widget repair",
    );
    expect(link?.querySelector(".task-link-status")?.textContent).toBe("Draft");
    expect(
      container.querySelector(".tool-header .tool-subtitle")?.textContent,
    ).not.toContain("Fix the widget");
    expect(
      Array.from(
        container.querySelectorAll(".tool-header .tool-subtitle-tag"),
        (tag) => tag.textContent,
      ),
    ).toEqual(["agentic", "draft"]);
    expect(link?.getAttribute("href")).toBe("/task/7");
  });

  it("shows the requested title in the default-open input of a completed call", () => {
    const root = roots.create();
    roots.render(createTask(createdTask), root);
    const body = root.querySelector<HTMLElement>(".tool-input-formatted")!;
    expect(body.textContent).toContain("Fix the widget");
    expect(body.textContent).toContain("Inspect the widget");
    expect(fieldLabels(body)).toEqual([]);
  });

  it("lets the header chip click bubble without opening tool input", async () => {
    const root = roots.create();
    roots.render(createTask(createdTask), root);
    const link = root.querySelector<HTMLAnchorElement>(
      '.tool-header a[data-testid="cydo-create-task-open"]',
    )!;
    const onClick = vi.fn((event: MouseEvent) => {
      event.preventDefault();
    });

    await act(() => {
      root.querySelector<HTMLElement>(".tool-header")!.click();
    });
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
    window.addEventListener("click", onClick);
    try {
      await act(() => {
        link.click();
      });
      expect(onClick).toHaveBeenCalledOnce();
      expect(root.querySelector(".tool-input-formatted")).toBeNull();
    } finally {
      window.removeEventListener("click", onClick);
    }
  });

  it("omits the link while pending and on error", () => {
    expect(
      render().querySelector('[data-testid="cydo-create-task-open"]'),
    ).toBeNull();
    expect(
      render({ ...createdTask, isError: true }).querySelector(
        '[data-testid="cydo-create-task-open"]',
      ),
    ).toBeNull();
  });
});

describe("CyDo result event links", () => {
  const roots = ownedRoots();
  const inputs = {
    Task: { tasks: [{ description: "Research", task_type: "research" }] },
    Ask: { tid: 7, message: "Ready?" },
    Answer: { qid: 42, message: "Yes" },
  };

  it.each([
    [
      "Task",
      {
        events: [{ status: "question", tid: 7, qid: 42, message: "Ready?" }],
      },
      "/task/7?qid=42&event=question_sent",
    ],
    [
      "Ask",
      {
        events: [{ status: "answered", tid: 7, qid: 42, message: "Yes" }],
      },
      "/task/7?qid=42&event=answer_sent",
    ],
    [
      "Answer",
      { status: "delivered", tid: 7, qid: 42 },
      "/task/7?qid=42&event=answer_received",
    ],
    [
      "Ask",
      { result: { status: "open", tid: 7, qid: 42 } },
      "/task/7?qid=42&event=question_received",
    ],
    [
      "Ask",
      { result: { status: "ready", tid: 7, qid: 42 } },
      "/task/7?qid=42&event=question_received",
    ],
    [
      "Ask",
      {
        result: {
          status: "in_progress",
          tid: 7,
          qid: 42,
          note: "Question sent.",
        },
      },
      "/task/7?qid=42&event=question_received",
    ],
    [
      "Ask",
      {
        result: {
          status: "complete",
          tid: 7,
          qid: 42,
          note: "Answer arrived.",
        },
      },
      "/task/7?qid=42&event=question_received",
    ],
    [
      "Answer",
      {
        result: {
          status: "complete",
          tid: 7,
          qid: 42,
          note: "Answer delivered.",
        },
      },
      "/task/7?qid=42&event=answer_received",
    ],
    [
      "Task",
      { tasks: [{ status: "success", tid: 7, summary: "Done" }] },
      "/task/7",
    ],
  ] as const)(
    "renders a linked result for %s with %j",
    (name, toolResult, href) => {
      const root = roots.create();
      roots.render(
        withTaskLinks(
          h(ToolCall, {
            name,
            toolServer: "cydo",
            driver: "claude",
            toolUseId: "tool-1",
            input: inputs[name],
            result: makeResult({ toolResult }),
          }),
          {
            getTaskEventHref: (tid, _task, event) =>
              withQuestionEvent(`/task/${tid}`, event),
          },
        ),
        root,
      );
      expect(
        root
          .querySelector('[data-testid="cydo-task-spec-open"]')
          ?.getAttribute("href"),
      ).toBe(href);
      if (name === "Answer")
        expect(
          root.querySelector('[data-testid="cydo-call-target-open"]'),
        ).toBeNull();
    },
  );
});

describe("callTarget", () => {
  it.each([
    ["Ask", { tid: 5 }, undefined, 5],
    ["Ask", { tid: 5 }, { targetTid: 9 }, 5],
    ["Ask", {}, { targetTid: 9 }, 9],
    ["Ask", {}, undefined, undefined],
    ["Ask", { tid: -1 }, { targetTid: 9 }, 9],
    ["Ask", { tid: -1 }, undefined, undefined],
    [
      "Answer",
      { qid: 3 },
      { targetTid: 9 },
      9,
      { qid: 3, event: "answer_received" },
    ],
    ["Answer", { qid: 3 }, undefined, undefined],
    ["Ask", { tid: 5 }, { qid: 3 }, 5, { qid: 3, event: "question_received" }],
    [
      "Request",
      { to: "integrator" },
      { targetTid: 9, qid: 3 },
      9,
      { qid: 3, event: "question_received" },
    ],
    ["Request", { to: "integrator" }, { targetTid: 9 }, 9],
    ["Task", { tid: 5 }, { targetTid: 9 }, undefined],
  ] as const)(
    "resolves %s with input %j and enrichment %j",
    (name, input, enrichment, tid, event?) => {
      expect(callTarget(name, "claude", "cydo", input, enrichment)).toEqual(
        tid === undefined ? undefined : { tid, event },
      );
    },
  );

  it("ignores a tool from another server with the same name", () => {
    expect(
      callTarget("Ask", "claude", "other", { tid: 5 }, { targetTid: 9 }),
    ).toBeUndefined();
  });
});

describe("CyDo carrier wait", () => {
  const roots = ownedRoots();
  const selector = '[data-testid="cydo-waiting"]';
  const runningGroup = '[data-testid="cydo-waiting-running"]';
  const waitTaskLink = '[data-testid="cydo-waiting-task-link"]';
  const rowLink = `a.task-link-row${waitTaskLink}`;
  const empty = { batches: [], questions: [] };
  const batches = [{ batch_id: 2, running: [3, 4], finished: 1 }];
  const questions = [{ qid: 42, target_tid: 7 }];
  const calls = {
    Task: {
      input: {
        tasks: ["First", "Second", "Third"].map((description) => ({
          description,
          prompt: "Proceed",
        })),
      },
      enrichment: {
        spawnedTids: new Map([
          [0, 3],
          [1, 4],
          [2, 5],
        ]),
      },
    },
    Ask: {
      input: { tid: -1, message: "Can I proceed?" },
      enrichment: { targetTid: 7 },
    },
    Request: {
      input: { to: "integrator", message: "Can I proceed?" },
      enrichment: { targetTid: 7 },
    },
    Answer: {
      input: { qid: 41, message: "Proceed" },
      enrichment: { targetTid: 7 },
    },
  };

  function renderWait(
    waiting: NonNullable<ItemEnrichment["waiting"]>,
    name: keyof typeof calls = "Task",
    result?: ToolResult,
    eventRoutes = false,
  ) {
    const root = roots.create();
    const { input, enrichment } = calls[name];
    roots.render(
      withTaskLinks(
        h(ToolCall, {
          name,
          toolServer: "cydo",
          driver: "claude",
          toolUseId: "carrier",
          input,
          enrichment: { ...enrichment, waiting },
          result,
        }),
        {
          getTaskEventHref: eventRoutes
            ? (tid, _task, event) => withQuestionEvent(`/task/${tid}`, event)
            : undefined,
        },
      ),
      root,
    );
    return root.querySelector(selector);
  }

  it("links a waiting question to its delivery and leaves the batch links plain", () => {
    const waiting = renderWait(
      { ...empty, batches, questions },
      "Task",
      undefined,
      true,
    )!;
    expect(
      Array.from(waiting.querySelectorAll(rowLink), (link) =>
        link.getAttribute("href"),
      ),
    ).toEqual(["/task/3", "/task/4", "/task/7?qid=42&event=question_received"]);
  });

  it("hides the wait when Task is waiting only on its own batch", () => {
    expect(renderWait({ ...empty, batches })).toBeNull();
  });

  it("shows running child links and the finished count when Task also has an open question", () => {
    const waiting = renderWait({ ...empty, batches, questions })!;
    const row = waiting.querySelector(runningGroup)!;
    expect(row.textContent).toContain("Sub-tasks · 1 of 3 finished");
    expect(
      Array.from(row.querySelectorAll(rowLink), (link) =>
        link.getAttribute("href"),
      ),
    ).toEqual(["/task/3", "/task/4"]);
    expect(waiting.querySelector(".task-link-chip")).toBeNull();
  });

  it("shows the second batch's progress and links in running order", () => {
    const waiting = renderWait({
      ...empty,
      batches: [...batches, { batch_id: 3, running: [8, 6], finished: 0 }],
    })!;
    expect(waiting.querySelector(".tool-result-label")?.textContent).toBe(
      "Waiting on",
    );
    const groups = waiting.querySelectorAll(runningGroup);
    expect(groups).toHaveLength(2);
    const second = groups[1]!;
    expect(second.textContent).toContain("Sub-tasks · 0 of 2 finished");
    expect(
      Array.from(second.querySelectorAll(rowLink), (link) =>
        link.getAttribute("href"),
      ),
    ).toEqual(["/task/8", "/task/6"]);
  });

  it("shows only the progress caption for a finished batch", () => {
    const waiting = renderWait(
      { ...empty, batches: [{ batch_id: 2, running: [], finished: 2 }] },
      "Ask",
    )!;
    expect(waiting.querySelector(runningGroup)?.textContent).toBe(
      "Sub-tasks · 2 of 2 finished",
    );
    expect(waiting.querySelectorAll(waitTaskLink)).toHaveLength(0);
  });

  it("hides the wait when Ask is waiting only on its own question", () => {
    expect(renderWait({ ...empty, questions }, "Ask")).toBeNull();
  });

  it("shows the wait when Ask has one question targeting another task", () => {
    expect(
      renderWait({ ...empty, questions: [{ qid: 42, target_tid: 8 }] }, "Ask"),
    ).not.toBeNull();
  });

  it("hides the wait when Request is waiting only on its own question", () => {
    expect(renderWait({ ...empty, questions }, "Request")).toBeNull();
  });

  it("shows the wait when a single Task batch includes a child the call did not spawn", () => {
    expect(
      renderWait({
        ...empty,
        batches: [{ batch_id: 2, running: [3, 6], finished: 0 }],
      }),
    ).not.toBeNull();
  });

  it("shows that a blocked Answer has delivered its reply", () => {
    const waiting = renderWait({ ...empty, questions }, "Answer")!;
    expect(waiting.querySelector(".tool-result-label")?.textContent).toBe(
      "Answer delivered, still waiting on",
    );
  });

  it("shows the question ID and target link when Ask is also waiting on a batch", () => {
    const row = renderWait(
      { ...empty, batches, questions },
      "Ask",
    )?.querySelector('[data-testid="cydo-waiting-question"]');
    expect(row?.textContent).toContain("Question 42 — answer from");
    const links = row!.querySelectorAll(rowLink);
    expect(links).toHaveLength(1);
    expect(links[0]?.getAttribute("href")).toBe("/task/7");
  });

  it("describes an empty wait", () => {
    expect(renderWait(empty)?.textContent).toContain(
      "No outstanding sub-tasks or questions; waiting for incoming questions",
    );
  });

  it("hides the wait once the tool result arrives", () => {
    const waiting = { ...empty, batches, questions };
    expect(renderWait(waiting)).not.toBeNull();
    expect(
      renderWait(waiting, "Task", { toolUseId: "carrier", content: "" }),
    ).toBeNull();
  });
});

describe("Idle task wait", () => {
  const roots = ownedRoots();

  function renderWait() {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        h(TaskWaitingView, {
          waiting: {
            batches: [{ batch_id: 2, running: [3, 4], finished: 1 }],
            questions: [{ qid: 42, target_tid: 7 }],
          },
        }),
      ),
      root,
    );
    return root.firstElementChild!;
  }

  it("shows a spinner and a single Waiting on title in the frame", () => {
    const waiting = renderWait();
    expect(waiting.getAttribute("data-testid")).toBe("task-waiting");
    expect(
      waiting.querySelector(
        ".task-waiting-header .tool-icon .tool-icon-spinner",
      ),
    ).not.toBeNull();
    expect(
      waiting.querySelector(".task-waiting-header .tool-name")?.textContent,
    ).toBe("Waiting on");
    expect(waiting.querySelector(".tool-result-label")).toBeNull();
    expect(waiting.textContent.match(/Waiting on/g)).toHaveLength(1);
  });

  it("links to running sub-tasks and question targets in rows", () => {
    expect(
      Array.from(renderWait().querySelectorAll("a.task-link-row"), (link) =>
        link.getAttribute("href"),
      ),
    ).toEqual(["/task/3", "/task/4", "/task/7"]);
  });
});

describe("CyDo call target link", () => {
  const roots = ownedRoots();
  const targetLink = '.tool-header [data-testid="cydo-call-target-open"]';
  const props = {
    toolServer: "cydo",
    driver: "claude",
    toolUseId: "target-call",
  };
  const message = "Keep this input collapsed";

  it.each([
    ["Ask", { tid: 7, message }, undefined],
    ["Answer", { qid: 3, message }, { targetTid: 7 }],
    ["Request", { to: "integrator", message }, { targetTid: 7 }],
  ] as const)(
    "shows one live target chip for a pending %s call",
    (name, input, enrichment) => {
      const root = roots.create();
      const task = {
        ...makeTaskState(7, true, false, "Investigate the widget"),
        isProcessing: true,
      };
      roots.render(
        withTaskLinks(h(ToolCall, { ...props, name, input, enrichment }), {
          tasks: new Map([["7", task]]),
        }),
        root,
      );

      expect(root.querySelectorAll(targetLink)).toHaveLength(1);
      const chip = root.querySelector(targetLink)!;
      expect(chip.matches("a.task-link-chip")).toBe(true);
      expect(chip.getAttribute("href")).toBe("/task/7");
      expect(chip.querySelector(".task-link-title")?.textContent).toBe(
        "Investigate the widget",
      );
      expect(chip.querySelector(".task-link-status")?.textContent).toBe(
        "Running",
      );
      expect(root.querySelector(".tool-header")?.textContent).not.toMatch(
        /Asked|Delivered|Answered by|Question from|Open\x20task/,
      );
      expect(root.querySelector("[data-testid='tool-result']")).toBeNull();
    },
  );

  it.each([true, false])(
    "renders the Ask event href when supported=%s",
    (eventRoutes) => {
      const root = roots.create();
      roots.render(
        withTaskLinks(
          h(ToolCall, {
            ...props,
            name: "Ask",
            input: { tid: 7 },
            enrichment: { qid: 42 },
          }),
          {
            getTaskEventHref: eventRoutes
              ? (tid, _task, event) => withQuestionEvent(`/task/${tid}`, event)
              : undefined,
          },
        ),
        root,
      );
      expect(root.querySelector(targetLink)?.getAttribute("href")).toBe(
        eventRoutes ? "/task/7?qid=42&event=question_received" : "/task/7",
      );
    },
  );

  it("shows a fallback title without status for an unknown Ask target", () => {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        h(ToolCall, { ...props, name: "Ask", input: { tid: 7, message } }),
      ),
      root,
    );

    const chip = root.querySelector(targetLink)!;
    expect(chip.querySelector(".task-link-title")?.textContent).toBe("Task #7");
    expect(chip.querySelector(".task-link-status")).toBeNull();
    const body = root.querySelector<HTMLElement>(".tool-input-formatted")!;
    expect(body.textContent).toContain(message);
    expect(fieldRows(body, "tid")).toHaveLength(0);
  });

  it("keeps the Ask input collapsed when the target chip is clicked", async () => {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        h(ToolCall, { ...props, name: "Ask", input: { tid: 7, message } }),
      ),
      root,
    );
    expect(root.querySelector(".tool-input-formatted")).not.toBeNull();

    await act(() => {
      root.querySelector<HTMLElement>(".tool-header")!.click();
    });
    expect(root.querySelector(".tool-input-formatted")).toBeNull();

    const chip = root.querySelector<HTMLAnchorElement>(targetLink)!;
    root.addEventListener(
      "click",
      (event) => {
        event.preventDefault();
      },
      { once: true },
    );
    await act(() => {
      chip.click();
    });
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
  });

  it("requires TaskRoutesContext for an explicit-tid Ask", () => {
    expect(() =>
      renderToString(h(ToolCall, { ...props, name: "Ask", input: { tid: 7 } })),
    ).toThrow(/TaskRoutesContext/);
  });

  it("renders the result task link independently of the header target", () => {
    const root = roots.create();
    roots.render(
      withTaskLinks(
        h(ToolCall, {
          ...props,
          name: "Answer",
          input: { qid: 3, message },
          enrichment: { targetTid: 7 },
          result: {
            toolUseId: props.toolUseId,
            content: "",
            toolResult: {
              tasks: [{ status: "completed", tid: 8, result_text: "Done" }],
            },
          },
        }),
      ),
      root,
    );

    expect(root.querySelector(targetLink)?.getAttribute("href")).toBe(
      "/task/7",
    );
    expect(
      root
        .querySelector(
          '[data-testid="tool-result"] [data-testid="cydo-task-spec-open"]',
        )
        ?.getAttribute("href"),
    ).toBe("/task/8");
  });

  it("adds the header link when only enrichment changes", () => {
    const root = roots.create();
    const call = { ...props, name: "Ask", input: { message } };
    roots.render(withTaskLinks(h(ToolCall, call)), root);
    expect(root.querySelector(targetLink)).toBeNull();

    roots.render(
      withTaskLinks(h(ToolCall, { ...call, enrichment: { targetTid: 7 } })),
      root,
    );
    expect(root.querySelector(targetLink)?.getAttribute("href")).toBe(
      "/task/7",
    );
  });
});

describe("Antigravity tool rendering", () => {
  const roots = ownedRoots();

  it("renders NotificationTimeoutSeconds as a tag, consumes WaitMsBeforeAsync, and shows non-zero exitCode", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "run_command",
              driver: "agy",
              toolUseId: "agy-cmd-1",
              input: {
                CommandLine: "exit 7",
                toolSummary: "Run failing command",
                NotificationTimeoutSeconds: 600,
                WaitMsBeforeAsync: 5000,
              },
              result: {
                toolUseId: "agy-cmd-1",
                content: "",
                isError: true,
                toolResult: { exitCode: 7 },
              },
            }),
          ),
        ),
        root,
      );
    });

    await actStep();

    const tags = Array.from(root.querySelectorAll(".tool-subtitle-tag")).map(
      (el) => el.textContent,
    );
    expect(tags).toContain("600s");
    expect(tags).not.toContain("5s");
    expect(tags).not.toContain("5000ms");

    const inputLabels = Array.from(
      root.querySelectorAll(".tool-input-formatted .field-label"),
    ).map((el) => el.textContent);
    expect(inputLabels).not.toContain("NotificationTimeoutSeconds:");
    expect(inputLabels).not.toContain("WaitMsBeforeAsync:");

    expect(root.querySelector(".tool-call.tool-error")).not.toBeNull();
    expect(root.querySelector(".unknown-result-fields")).toBeNull();
    const exitCodeField = Array.from(
      root.querySelectorAll(".tool-result-section .tool-input-field"),
    ).find(
      (field) =>
        field.querySelector(".field-label")?.textContent === "exit_code:",
    );
    expect(exitCodeField).toBeDefined();
    expect(
      exitCodeField?.querySelector(".field-value")?.textContent.trim(),
    ).toBe("7");
  });

  it("omits exit_code metadata when agy run_command exits 0", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "run_command",
              driver: "agy",
              toolUseId: "agy-cmd-0",
              input: {
                CommandLine: "printf ok",
                WaitMsBeforeAsync: 5000,
              },
              result: {
                toolUseId: "agy-cmd-0",
                content: "ok",
                isError: false,
                toolResult: { exitCode: 0 },
              },
            }),
          ),
        ),
        root,
      );
    });

    await actStep();

    expect(root.querySelector(".tool-call.tool-error")).toBeNull();
    expect(root.querySelector(".unknown-result-fields")).toBeNull();
    expect(root.textContent).not.toContain("exit_code:");
  });

  it("omits the Result disclosure when agy run_command exits 0 with no output", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "run_command",
              driver: "agy",
              toolUseId: "agy-cmd-true",
              input: {
                CommandLine: "true",
                WaitMsBeforeAsync: 5000,
              },
              result: {
                toolUseId: "agy-cmd-true",
                content: "",
                isError: false,
                toolResult: { exitCode: 0 },
              },
            }),
          ),
        ),
        root,
      );
    });

    await actStep();

    expect(root.querySelector(".tool-call.tool-error")).toBeNull();
    expect(root.querySelector(".tool-result-header")).toBeNull();
  });

  it("renders agy read_file ByteOffset in subtitle and strips header and exact colon line numbers", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-1",
              input: {
                Path: "/workspace/sample.ts",
                StartLine: 1,
                EndLine: 2,
                ByteOffset: 1024,
              },
              result: {
                toolUseId: "agy-read-1",
                content:
                  "Showing lines 1-2 of 2\n1: const x = 1;\n2: export { x };",
                isError: false,
              },
            }),
          ),
        ),
        root,
      );
    });

    expect(root.querySelector(".tool-subtitle-path")?.textContent).toBe(
      "/workspace/sample.ts",
    );
    expect(root.textContent).toContain("(1–2)");
    expect(root.textContent).toContain("(byte 1024+)");

    // Expand the tool input so any unconsumed ByteOffset spill into raw fields would be visible.
    const toolHeader = root.querySelector<HTMLElement>(".tool-header");
    expect(toolHeader).not.toBeNull();
    await act(() => {
      toolHeader!.click();
    });
    const labels = Array.from(root.querySelectorAll(".field-label")).map(
      (el) => el.textContent,
    );
    expect(labels).not.toContain("ByteOffset:");

    const resultHeader = root.querySelector(
      ".tool-result-header",
    ) as HTMLElement;
    expect(resultHeader).not.toBeNull();
    await act(() => {
      resultHeader.click();
    });
    const gutters = Array.from(root.querySelectorAll(".line-number")).map(
      (el) => el.textContent,
    );
    expect(gutters).toEqual(["1: ", "2: "]);
    expect(root.querySelector(".tool-result")?.textContent).not.toContain(
      "Showing lines",
    );
  });

  it("passes row 0 verbatim on partial agy read_file with ByteOffset and strips only guaranteed gutters on rows 1+", async () => {
    // Case 1: ByteOffset slices into line 2 right after agy's "2: " gutter so row 0
    // begins with literal "2: literal" while row 1 has generated gutter "3: ".
    const root1 = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-offset-1",
              input: {
                Path: "/workspace/notes.md",
                ByteOffset: 10,
              },
              result: {
                toolUseId: "agy-read-offset-1",
                content:
                  "Partial read (lines 1-3 of 3). Showing bytes 10-28 of 28 in this line range.\n2: literal\n3: trailer",
                isError: false,
              },
            }),
          ),
        ),
        root1,
      );
    });
    const header1 = root1.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      header1!.click();
    });
    const md1 = root1.querySelector(".markdown")?.textContent ?? "";
    expect(md1).toContain("2: literal");
    expect(md1).toContain("trailer");
    expect(md1).not.toContain("3: trailer");
    expect(md1).not.toContain("Partial read");

    // Case 2: ByteOffset starts on the final row with no subsequent row; row 0 is
    // passed verbatim without guessing.
    const root2 = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-offset-2",
              input: {
                Path: "/workspace/notes.md",
                ByteOffset: 9,
              },
              result: {
                toolUseId: "agy-read-offset-2",
                content:
                  "Partial read (lines 1-2 of 2). Showing bytes 9-23 of 23 in this line range.\n2: 2: literal",
                isError: false,
              },
            }),
          ),
        ),
        root2,
      );
    });
    const header2 = root2.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      header2!.click();
    });
    const md2 = root2.querySelector(".markdown")?.textContent ?? "";
    expect(md2).toContain("2: 2: literal");
    expect(md2).not.toContain("Partial read");
  });

  it("parses byte-capped agy read_file headers at ByteOffset 0 and ByteOffset > 0", async () => {
    // Byte-capped at offset 0: row 0 starts at a real gutter "1: " and renders Markdown heading.
    const root0 = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-cap-0",
              input: { Path: "/workspace/large.md" },
              result: {
                toolUseId: "agy-read-cap-0",
                content:
                  "Partial read (lines 1-800 of 1601). Showing bytes 0-46080 of 52719 in this line range, truncated at the 46080-byte limit. To read the rest of this line range, call this tool again with the same StartLine and EndLine and ByteOffset=46080.\n1: # native capped read heading\n2: body line",
                isError: false,
              },
            }),
          ),
        ),
        root0,
      );
    });
    const header0 = root0.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      header0!.click();
    });
    expect(root0.querySelector(".markdown h1")?.textContent).toBe(
      "native capped read heading",
    );
    expect(root0.querySelector(".markdown")?.textContent).not.toContain(
      "Partial read",
    );

    // Byte-capped at offset > 0: row 0 is passed verbatim while row 1 strips its gutter.
    const rootPos = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-cap-pos",
              input: {
                Path: "/workspace/large.md",
                StartLine: 1,
                EndLine: 800,
                ByteOffset: 46080,
              },
              result: {
                toolUseId: "agy-read-cap-pos",
                content:
                  "Partial read (lines 1-800 of 1601). Showing bytes 46080-92160 of 100000 in this line range, truncated at the 46080-byte limit. To read the rest of this line range, call this tool again with the same StartLine and EndLine and ByteOffset=92160.\n700: literal prefix\n701: next line",
                isError: false,
              },
            }),
          ),
        ),
        rootPos,
      );
    });
    const headerPos = rootPos.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      headerPos!.click();
    });
    const mdPos = rootPos.querySelector(".markdown")?.textContent ?? "";
    expect(mdPos).toContain("700: literal prefix");
    expect(mdPos).toContain("next line");
    expect(mdPos).not.toContain("701: next line");
    expect(mdPos).not.toContain("Partial read");
  });

  it("drops a trailing partial gutter when a capped agy read_file cuts mid-gutter at offset 0 and offset > 0", async () => {
    const text0 = "x".repeat(46074);
    const root0 = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-cap-gutter-0",
              input: { Path: "/workspace/probe-cap-gutter.ts" },
              result: {
                toolUseId: "agy-cap-gutter-0",
                content: `Partial read (lines 1-2 of 2). Showing bytes 0-46080 of 46085 in this line range, truncated at the 46080-byte limit. To read the rest of this line range, call this tool again with the same StartLine and EndLine and ByteOffset=46080.\n1: ${text0}\n2:`,
                isError: false,
              },
            }),
          ),
        ),
        root0,
      );
    });
    const header0 = root0.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      header0!.click();
    });
    const pre0 = root0.querySelector("pre.tool-result");
    expect(pre0).not.toBeNull();
    const copy0 = pre0!.cloneNode(true) as HTMLElement;
    copy0.querySelectorAll(".line-number").forEach((el) => {
      el.remove();
    });
    expect(copy0.textContent).toBe(`${text0}\n`);

    const textPos = "x".repeat(46077);
    const rootPos = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-cap-gutter-pos",
              input: {
                Path: "/workspace/probe-cap-pos-gutter.ts",
                ByteOffset: 6,
              },
              result: {
                toolUseId: "agy-cap-gutter-pos",
                content: `Partial read (lines 1-2 of 2). Showing bytes 6-46086 of 46091 in this line range, truncated at the 46080-byte limit. To read the rest of this line range, call this tool again with the same StartLine and EndLine and ByteOffset=46086.\n${textPos}\n2:`,
                isError: false,
              },
            }),
          ),
        ),
        rootPos,
      );
    });
    const headerPos = rootPos.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      headerPos!.click();
    });
    const prePos = rootPos.querySelector("pre.tool-result");
    expect(prePos).not.toBeNull();
    const copyPos = prePos!.cloneNode(true) as HTMLElement;
    copyPos.querySelectorAll(".line-number").forEach((el) => {
      el.remove();
    });
    expect(copyPos.textContent).toBe(`${textPos}\n`);
  });

  it("preserves a trailing lone CR when stripping the agy no-newline footer", async () => {
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-lone-cr",
              input: { Path: "/workspace/lone-cr.ts" },
              result: {
                toolUseId: "agy-read-lone-cr",
                content:
                  "Showing lines 1-1 of 1\n1: alpha\r\n(no newline at end of file)",
                isError: false,
              },
            }),
          ),
        ),
        root,
      );
    });
    const header = root.querySelector<HTMLElement>(".tool-result-header");
    await act(() => {
      header!.click();
    });
    const pre = root.querySelector("pre.tool-result");
    expect(pre).not.toBeNull();
    expect(pre?.textContent).toBe("1: alpha\r");
  });

  it.each([
    {
      label: "LF-terminated file at exact EOF",
      content:
        "Partial read (lines 1-1 of 1). Showing bytes 8-8 of 8 in this line range.\n",
    },
    {
      label: "unterminated file at exact EOF",
      content:
        "Partial read (lines 1-1 of 1). Showing bytes 8-8 of 8 in this line range.\n\n(no newline at end of file)",
    },
  ])(
    "omits the drawer for agy read_file with zero body rows ($label)",
    async ({ content }) => {
      const root = roots.create();
      await act(() => {
        roots.render(
          withTaskLinks(
            h(
              HighlightGateContext.Provider,
              { value: false },
              h(ToolCall, {
                name: "read_file",
                driver: "agy",
                toolUseId: "agy-read-eof",
                input: { Path: "/workspace/offset-at-end.ts", ByteOffset: 8 },
                result: {
                  toolUseId: "agy-read-eof",
                  content,
                  isError: false,
                },
              }),
            ),
          ),
          root,
        );
      });
      expect(root.querySelector(".tool-call")).not.toBeNull();
      expect(root.querySelector(".tool-result-header")).toBeNull();
      expect(root.querySelector(".tool-result-container")).toBeNull();
    },
  );

  it("excludes Showing lines header and no-newline footer from agy read_file SVG preview", async () => {
    const svg =
      '<svg xmlns="http://www.w3.org/2000/svg" width="12" height="10"><rect width="12" height="10" fill="red"/></svg>';
    const root = roots.create();
    await act(() => {
      roots.render(
        withTaskLinks(
          h(
            HighlightGateContext.Provider,
            { value: false },
            h(ToolCall, {
              name: "read_file",
              driver: "agy",
              toolUseId: "agy-read-svg",
              input: { Path: "/workspace/icon.svg" },
              result: {
                toolUseId: "agy-read-svg",
                content: `Showing lines 1-1 of 1\n1: ${svg}\n(no newline at end of file)`,
                isError: false,
              },
            }),
          ),
        ),
        root,
      );
    });

    const resultHeader = root.querySelector(
      ".tool-result-header",
    ) as HTMLElement;
    await act(() => {
      resultHeader.click();
    });
    const img = root.querySelector<HTMLImageElement>("img");
    expect(img).not.toBeNull();
    expect(img?.getAttribute("src")).toBe(
      `data:image/svg+xml,${encodeURIComponent(svg)}`,
    );
  });

  it("preserves literal colon prefixes in shared ReadResult (Claude Bash git show)", async () => {
    useRealShellSemantic = true;
    try {
      const root = roots.create();
      await act(() => {
        roots.render(
          withTaskLinks(
            h(
              HighlightGateContext.Provider,
              { value: false },
              h(ToolCall, {
                name: "Bash",
                driver: "claude",
                toolUseId: "claude-git-show",
                input: { command: "git show HEAD:colon-prefix.md" },
                result: {
                  toolUseId: "claude-git-show",
                  content: "12: RELEASE MARKER\n34: SECOND MARKER\n",
                  toolResult: {
                    stdout: "12: RELEASE MARKER\n34: SECOND MARKER\n",
                  },
                  isError: false,
                },
              }),
            ),
          ),
          root,
        );
      });
      await actStep();
      if (!root.querySelector(".tool-result-container")) {
        const header = root.querySelector<HTMLElement>(".tool-result-header");
        expect(header).not.toBeNull();
        await act(() => {
          header!.click();
        });
      }
      await actPoll({
        description: "semantic shell markdown read",
        ready: () => root.querySelector(".markdown") !== null,
      });
      const markdownText = root.querySelector(".markdown")?.textContent ?? "";
      expect(markdownText).toContain("12: RELEASE MARKER");
      expect(markdownText).toContain("34: SECOND MARKER");
    } finally {
      useRealShellSemantic = false;
    }
  });

  it.each([
    {
      name: "read_file",
      input: {
        Path: "/workspace/read.ts",
      },
    },
    {
      name: "edit_file",
      input: {
        Path: "/workspace/edited.ts",
        Target: "old",
        Replacement: "new",
      },
    },
    {
      name: "write_file",
      input: {
        Path: "/workspace/written.ts",
        Content: "hello\n",
      },
    },
  ])(
    "shows the file-viewer button in the header for agy/$name",
    async ({ name, input }) => {
      const root = roots.create();
      const onViewFile = vi.fn();
      await act(() => {
        roots.render(
          withTaskLinks(
            h(
              HighlightGateContext.Provider,
              { value: false },
              h(ToolCall, {
                name,
                driver: "agy",
                toolUseId: `agy-${name}`,
                input,
                onViewFile,
              }),
            ),
          ),
          root,
        );
      });

      const button = root.querySelector<HTMLButtonElement>(
        ".tool-header .tool-view-file",
      );
      expect(button).not.toBeNull();
      await act(() => {
        button!.click();
      });
      expect(onViewFile).toHaveBeenCalledWith(input.Path);
    },
  );
});

describe("third-party MCP structured results", () => {
  const roots = ownedRoots();

  it.each([
    { driver: "codex", toolServer: "fixture", diagnostic: false },
    { driver: "copilot", toolServer: "fixture", diagnostic: false },
    { driver: "copilot", toolServer: undefined, diagnostic: true },
    { driver: "copilot", toolServer: "cydo", diagnostic: true },
  ])(
    "separates structured content from diagnostics for $driver/$toolServer",
    async ({ driver, toolServer, diagnostic }) => {
      const root = roots.create();
      const toolResult = { note: "fixture output", count: 1 };
      roots.render(
        withTaskLinks(
          h(ToolCall, {
            name: "structured_note",
            driver,
            toolServer,
            input: {},
            result: makeResult({ toolResult }, JSON.stringify(toolResult)),
          }),
        ),
        root,
      );
      if (!root.querySelector(".tool-result-container")) {
        await act(() => {
          root.querySelector<HTMLElement>(".tool-result-header")!.click();
        });
      }
      const result = root.querySelector<HTMLElement>(".tool-result-container")!;
      expect(root.querySelector(".unknown-result-fields") !== null).toBe(
        diagnostic,
      );
      if (!diagnostic) {
        expect(fieldRows(result, "note")).toHaveLength(0);
        expect(result.textContent).toContain(JSON.stringify(toolResult));
        expect(result.textContent.match(/fixture output/g)).toHaveLength(1);
      }
    },
  );

  it.each([
    { content: "Server explanation", isError: false },
    { content: "Server error explanation", isError: true },
    { content: "", isError: false },
  ])(
    "selects MCP text or the payload when text is missing ($content)",
    async ({ content, isError }) => {
      const root = roots.create();
      const toolResult = { note: "fixture output" };
      roots.render(
        withTaskLinks(
          h(ToolCall, {
            name: "structured_note",
            driver: "codex",
            toolServer: "fixture",
            input: {},
            result: makeResult({ isError, toolResult }, content),
          }),
        ),
        root,
      );
      if (!root.querySelector(".tool-result-container")) {
        await act(() => {
          root.querySelector<HTMLElement>(".tool-result-header")!.click();
        });
      }
      const result = root.querySelector<HTMLElement>(".tool-result-container")!;
      expect(result.textContent.trim()).toBe(content || "note: fixture output");
    },
  );

  it("reports unknown Claude MCP envelope fields alongside structured content", async () => {
    const root = roots.create();
    const structuredContent = { note: "fixture output", count: 1 };
    const content = JSON.stringify(structuredContent);
    roots.render(
      withTaskLinks(
        h(ToolCall, {
          name: "structured_note",
          driver: "claude",
          toolServer: "fixture",
          input: {},
          result: makeResult(
            {
              toolResult: {
                content,
                structuredContent,
                unexpectedEnvelopeField: true,
              },
            },
            [{ type: "text", text: content }],
          ),
        }),
      ),
      root,
    );
    if (!root.querySelector(".tool-result-container")) {
      await act(() => {
        root.querySelector<HTMLElement>(".tool-result-header")!.click();
      });
    }
    const unknown = root.querySelector<HTMLElement>(".unknown-result-fields")!;
    expect(fieldRows(unknown, "unexpectedEnvelopeField")).toHaveLength(1);
    expect(unknown.querySelectorAll(".tool-input-field")).toHaveLength(1);
  });
});
