// @vitest-environment jsdom
import { render as renderToString } from "preact-render-to-string";
import { expect, it } from "vitest";
import { decodeStreamingAskQuestions } from "../askUserQuestion";
import { estimateHeight, messageInset } from "../messageHeight";
import { toolContextRecord } from "../test-support/toolHeightFixtures";
import { withTaskLinks } from "../test-support/taskLinks";
import { blockToolCall } from "../toolInput";
import type { Block } from "../types";
import { AssistantMessage } from "./AssistantMessage";
import {
  toolCallHeightSegments,
  toolInputView,
  walkToolTree,
} from "./ToolCall";

type ToolBlock = Extract<Block, { type: "tool_use" }>;

function block(name: string, fields: Partial<ToolBlock>): ToolBlock {
  return {
    type: "tool_use",
    itemId: name,
    creationOrder: 1,
    text: "",
    driver: "claude",
    name,
    completed: true,
    ...fields,
  };
}

function height(tool: Block, width = 648): number {
  const segments = toolCallHeightSegments(tool, 0);
  expect(segments).not.toBeNull();
  return estimateHeight({ inset: messageInset, segments: segments! }, width);
}

function markup(tool: Block): HTMLDivElement {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    withTaskLinks(
      <AssistantMessage
        message={{ id: tool.itemId, type: "assistant", content: [] }}
        resolvedBlocks={[tool]}
        onViewFile={() => {}}
      />,
    ),
  );
  return root;
}

it("models the default SVG preview independently of the source line count", () => {
  function writeSvg(circles: number): Block {
    const content = [
      '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="120">',
      ...Array.from(
        { length: circles },
        (_, i) => `<circle cx="${i}" cy="60" r="2" fill="#6a5acd" />`,
      ),
      "</svg>",
    ].join("\n");
    return block("Write", {
      input: { file_path: "/workspace/chart.svg", content },
      result: {
        toolUseId: "Write",
        content: "File created successfully at: /workspace/chart.svg",
      },
    });
  }
  const short = writeSvg(1);
  const long = writeSvg(300);
  for (const tool of [short, long]) {
    const rendered = markup(tool);
    expect(
      rendered.querySelector(".tool-input-formatted .tool-result-image"),
    ).not.toBeNull();
    expect(rendered.querySelector("pre.write-content")).toBeNull();
  }
  expect(Math.abs(height(long) - height(short))).toBeLessThan(30);
});

it("counts the shared context of a Claude Edit fragment once", () => {
  const oldString = Array.from(
    { length: 240 },
    (_, i) => `setting_${i} = "preserved value";`,
  ).join("\n");
  const tool = block("Edit", {
    input: {
      file_path: "/workspace/settings.js",
      old_string: oldString,
      new_string: oldString.replace(
        'setting_119 = "preserved value"',
        'setting_119 = "updated value"',
      ),
    },
    result: {
      toolUseId: "Edit",
      isError: true,
      content: "String to replace not found in file.",
    },
  });
  const rendered = markup(tool);
  expect(rendered.querySelectorAll(".diff-context")).toHaveLength(239);
  expect(rendered.querySelectorAll(".diff-removed, .diff-added")).toHaveLength(
    2,
  );
  const singleLine = {
    ...tool,
    input: {
      file_path: "/workspace/settings.js",
      old_string: 'setting_119 = "preserved value";',
      new_string: 'setting_119 = "updated value";',
    },
  };
  expect(Math.abs(height(tool) - height(singleLine) - 239 * 16.8)).toBeLessThan(
    2,
  );
});

it.each(["stream", "stdin", "result"] as const)(
  "models the visible width of color-only ANSI sequences in Bash %s output",
  (phase) => {
    const plain = "warning ".repeat(40);
    const colored = Array.from(
      { length: 40 },
      () => "\x1b[38;2;120;150;225mwarning\x1b[0m ",
    ).join("");
    function call(output: string): Block {
      return block("Bash", {
        input: { command: "./check-compiled-files" },
        ...(phase !== "result"
          ? {
              completed: false,
              [phase === "stdin" ? "stdin" : "output"]: output,
            }
          : {
              result: {
                toolUseId: "Bash",
                content: output,
                toolResult: { stdout: output },
              },
            }),
      });
    }
    const plainTool = call(plain);
    const coloredTool = call(colored);
    const selector = {
      stream: ".streaming-output",
      stdin: ".streaming-stdin",
      result: ".tool-result-container pre",
    }[phase];
    expect(markup(plainTool).querySelector(selector)?.textContent).toBe(plain);
    expect(markup(coloredTool).querySelector(selector)?.textContent).toBe(
      plain,
    );
    expect(height(coloredTool)).toBe(height(plainTool));
  },
);

it("counts the visible summary of closed Agent details and skips their body", () => {
  const agent = (usage?: Record<string, unknown>) =>
    block("Agent", {
      input: { description: "Review files", prompt: "Review the files" },
      result: {
        toolUseId: "Agent",
        content: "Review complete.",
        toolResult: usage,
      },
    });
  const noDetails = agent();
  const details = agent({ totalDurationMs: 1200, usage: { note: "short" } });
  const longDetails = agent({
    totalDurationMs: 1200,
    usage: { note: "hidden usage data ".repeat(1000) },
  });
  const disclosure = markup(longDetails).querySelector(
    "details.agent-result-details",
  );
  expect(disclosure?.hasAttribute("open")).toBe(false);
  expect(disclosure?.querySelector("summary")?.textContent).toBe("1.2s");
  expect(disclosure?.querySelector("pre")?.textContent).toContain(
    "hidden usage data",
  );
  expect(height(details)).toBeGreaterThan(height(noDetails));
  expect(height(longDetails)).toBe(height(details));
});

it("keeps a pending CyDo Task title on one line", () => {
  const task = (description: string) =>
    block("Task", {
      toolServer: "cydo",
      completed: false,
      input: {
        tasks: [
          { task_type: "research", description, prompt: "Review files" },
          {
            task_type: "research",
            description: "Second task",
            prompt: "Check tests",
          },
        ],
      },
    });
  const short = task("Review");
  const title = "Review the implementation and report findings "
    .repeat(35)
    .trim();
  const long = task(title);
  expect(
    markup(long).querySelector(".task-link-pending .task-link-title")
      ?.textContent,
  ).toBe(title);
  expect(height(long, 368)).toBe(height(short, 368));
});

it("keeps file-list path buttons on one line each", () => {
  const patch = (path: string) =>
    block("apply_patch", {
      driver: "codex",
      input: {
        input: [
          "*** Begin Patch",
          `*** Add File: ${path}`,
          "+new",
          "*** Add File: second.txt",
          "+second",
          "*** End Patch",
        ].join("\n"),
      },
    });
  const path = "nested/".repeat(90) + "first.txt";
  const short = patch("first.txt");
  const long = patch(path);
  const buttons = markup(long).querySelectorAll("button.tool-subtitle-path");
  expect([...buttons].map((button) => button.textContent)).toEqual([
    path,
    "second.txt",
  ]);
  function fileListAndHeaderHeight(tool: Block) {
    const call = blockToolCall(tool);
    const { body } = toolInputView(
      call.name,
      call.toolServer,
      call.driver,
      call.input,
      call,
    );
    // The path also appears in the diff body. Its layout is independent of
    // the file-list buttons above it.
    const bodyHeight = estimateHeight(
      { inset: messageInset, segments: walkToolTree(body)! },
      368,
    );
    return height(tool, 368) - bodyHeight;
  }
  expect(fileListAndHeaderHeight(long)).toBeCloseTo(
    fileListAndHeaderHeight(short),
    0,
  );
});

it("keeps a WebSearch result link title on one line", () => {
  const search = (title: string) =>
    block("WebSearch", {
      input: { query: "sample search" },
      result: {
        toolUseId: "WebSearch",
        content: `Links: ${JSON.stringify([{ title, url: "https://example.com/guide" }])}`,
      },
    });
  const title = "A guide with a very long title ".repeat(45).trim();
  const short = search("Guide");
  const long = search(title);
  expect(markup(long).querySelector(".web-search-link")?.textContent).toBe(
    title,
  );
  expect(height(long, 368)).toBe(height(short, 368));
});

it("adds height for each hunk header with the same diff body", () => {
  function patch(hunkCount: number) {
    const changesPerHunk = 20 / hunkCount;
    const diff = Array.from({ length: hunkCount }, (_, index) => {
      const start = index * (changesPerHunk + 3) + 1;
      return [
        `@@ -${start},${changesPerHunk} +${start},${changesPerHunk} @@`,
        ...Array<string>(changesPerHunk).fill("-before"),
        ...Array<string>(changesPerHunk).fill("+after"),
      ].join("\n");
    }).join("\n");
    return block("fileChange", {
      driver: "codex",
      input: {
        changes: [
          { path: "/workspace/file.txt", kind: { type: "update" }, diff },
        ],
      },
    });
  }

  const single = patch(1);
  const split = patch(20);
  for (const [tool, count] of [
    [single, 1],
    [split, 20],
  ] as const) {
    const rendered = markup(tool);
    expect(rendered.querySelectorAll(".diff-header")).toHaveLength(count);
    expect(
      rendered.querySelectorAll(".diff-removed, .diff-added"),
    ).toHaveLength(40);
  }
  expect(height(split, 368) - height(single, 368)).toBeCloseTo(19 * 18.8, -1);
});

it("packs sixteen short WebSearch links into more rows at 368px than at 648px", () => {
  const links = Array.from({ length: 16 }, (_, index) => ({
    title: `Guide ${String(index + 1).padStart(2, "0")}`,
    url: `https://example.com/guide/${index + 1}`,
  }));
  function search(count: number) {
    return block("WebSearch", {
      input: { query: "sample search" },
      result: {
        toolUseId: "WebSearch",
        content: `Links: ${JSON.stringify(links.slice(0, count))}`,
      },
    });
  }

  const many = search(16);
  const one = search(1);
  expect(
    [
      ...markup(many).querySelectorAll(".web-search-links .web-search-link"),
    ].map((link) => link.textContent),
  ).toEqual(links.map(({ title }) => title));
  // Compare with one link to isolate link rows from the rest of the tool.
  expect(height(many, 368) - height(one, 368)).toBeGreaterThanOrEqual(110);
  expect(height(many, 368) - height(one, 368)).toBeLessThanOrEqual(150);
  expect(height(many, 648) - height(one, 648)).toBeGreaterThanOrEqual(40);
  expect(height(many, 648) - height(one, 648)).toBeLessThanOrEqual(84);
});

it("counts the closed tool context summary without counting its hidden payload", () => {
  const noContext = block("Bash", {
    input: { command: "./check" },
    result: { toolUseId: "Bash", content: "Done" },
  });
  const withContext = { ...noContext, contextRecords: [toolContextRecord] };
  const payload = "hidden context marker\n".repeat(120);
  const withLongContext = {
    ...noContext,
    contextRecords: [{ ...toolContextRecord, model_text: [payload] }],
  };

  const disclosure = markup(withLongContext).querySelector(
    "details.context-disclosure-footer",
  );
  expect(disclosure?.hasAttribute("open")).toBe(false);
  expect(disclosure?.querySelector("summary")?.textContent).toBe(
    `+ ${toolContextRecord.category}`,
  );
  expect(disclosure?.textContent).not.toContain("hidden context marker");
  expect(height(withContext) - height(noContext)).toBe(23);
  expect(height(withLongContext)).toBe(height(withContext));
});

function fileChanges(paths: readonly string[]) {
  return block("fileChange", {
    driver: "codex",
    input: {
      changes: paths.map((path) => ({
        path,
        kind: { type: "update" },
        diff: "@@ -1 +1 @@\n-before\n+after",
      })),
    },
  });
}

it("adds spacing for each structured Codex file change", () => {
  const paths = Array.from({ length: 8 }, (_, i) => `file-${i}.txt`);
  const small = fileChanges(paths.slice(0, 2));
  const large = fileChanges(paths);
  for (const [tool, count] of [
    [small, 2],
    [large, 8],
  ] as const) {
    const rendered = markup(tool);
    expect(rendered.querySelectorAll(".filechange-meta")).toHaveLength(count);
    expect(
      rendered.querySelectorAll(".filechange-change .diff-header"),
    ).toHaveLength(count);
    expect(
      rendered.querySelectorAll(".diff-removed, .diff-added"),
    ).toHaveLength(2 * count);
  }
  expect(height(large) - height(small)).toBe(638);
});

it("counts the visible raw source and narrow wrapping of multi-file apply_patch", () => {
  const sources = Array.from({ length: 8 }, (_, i) =>
    [
      `*** Update File: /workspace/src/file-0${i}.txt`,
      "@@",
      "-before",
      "+after",
    ].join("\n"),
  );
  function patch(count: number) {
    return block("apply_patch", {
      driver: "codex",
      input: {
        input: [
          "*** Begin Patch",
          ...sources.slice(0, count),
          "*** End Patch",
        ].join("\n"),
      },
    });
  }

  const small = patch(2);
  const large = patch(8);
  for (const [tool, count] of [
    [small, 2],
    [large, 8],
  ] as const) {
    const previews = markup(tool).querySelectorAll(
      ".filechange-change pre.write-content",
    );
    expect([...previews].map((preview) => preview.textContent)).toEqual(
      sources.slice(0, count),
    );
  }
  const wideGrowth = height(large, 648) - height(small, 648);
  const narrowGrowth = height(large, 368) - height(small, 368);
  expect({ wideGrowth, extraNarrowGrowth: narrowGrowth - wideGrowth }).toEqual({
    wideGrowth: 6 * 156,
    // At 368px each added card needs a 16px source line and a 21px metadata row.
    extraNarrowGrowth: 6 * (16 + 21),
  });
});

it("adds a metadata row for a long structured file-change path at 368px", () => {
  const path = "/workspace/src/config/default-settings.txt";
  const short = fileChanges(["settings.txt", "other.txt"]);
  const long = fileChanges([path, "other.txt"]);
  const rendered = markup(long);
  const meta = rendered.querySelector(".filechange-meta");
  expect(meta?.querySelector(".tool-subtitle-tag")?.textContent).toBe("Patch");
  expect(meta?.querySelector(".tool-subtitle-path")?.textContent).toBe(path);
  expect(meta?.querySelector(".btn-copy")).not.toBeNull();
  const diffText = (root: HTMLElement) =>
    [...root.querySelectorAll(".diff-removed, .diff-added")].map(
      (line) => line.textContent,
    );
  expect(diffText(rendered)).toHaveLength(4);
  expect(diffText(rendered)).toEqual(diffText(markup(short)));

  expect(height(long, 648)).toBe(height(short, 648));
  expect(height(long, 368) - height(short, 368)).toBe(21);
});

it("counts each following CyDo task spec with its shared border", () => {
  function tasks(count: number) {
    return block("Task", {
      toolServer: "cydo",
      completed: false,
      input: {
        tasks: Array.from({ length: count }, () => ({
          task_type: "research",
          description: "Review",
          prompt: "Review files",
        })),
      },
    });
  }

  const single = tasks(1);
  const multiple = tasks(5);
  expect(markup(single).querySelectorAll(".cydo-task-spec")).toHaveLength(1);
  expect(
    markup(multiple).querySelectorAll(".cydo-task-spec + .cydo-task-spec"),
  ).toHaveLength(4);
  expect(height(multiple) - height(single)).toBe(285);
});

function ask(questionCount: number, optionCount: number) {
  const questions = Array.from({ length: questionCount }, (_, index) => ({
    question: `Run check ${index + 1}?`,
    header: "Checks",
    multiSelect: false,
    options: Array.from({ length: optionCount }, (_, option) => ({
      label: `Option ${option + 1}`,
      description: "Run the check",
    })),
  }));
  return block("AskUserQuestion", {
    input: { questions },
    result: { toolUseId: "AskUserQuestion", content: "Answered" },
    ask: { questions: decodeStreamingAskQuestions(questions) },
  });
}

it("adds the separation above each following AskUserQuestion card", () => {
  const single = ask(1, 2);
  const multiple = ask(4, 2);
  expect(markup(single).querySelectorAll(".ask-question")).toHaveLength(1);
  expect(
    markup(multiple).querySelectorAll(".ask-question + .ask-question"),
  ).toHaveLength(3);
  expect(height(multiple) - height(single)).toBe(3 * 172);
});

it("adds the box and row gap for each additional AskUserQuestion option", () => {
  const fewer = ask(1, 2);
  const more = ask(1, 4);
  expect(
    markup(fewer).querySelectorAll(".ask-options > .ask-option"),
  ).toHaveLength(2);
  expect(
    markup(more).querySelectorAll(".ask-options > .ask-option"),
  ).toHaveLength(4);
  expect(height(more) - height(fewer)).toBe(2 * 54.5);
});

it("adds one padded line for each short TodoWrite item", () => {
  const todos = (count: number) =>
    block("TodoWrite", {
      input: {
        todos: Array.from({ length: count }, () => ({
          content: "Review files",
          status: "completed",
        })),
      },
    });
  const single = todos(1);
  const multiple = todos(6);
  expect(markup(single).querySelectorAll(".todo-item")).toHaveLength(1);
  expect(markup(multiple).querySelectorAll(".todo-item")).toHaveLength(6);
  expect(height(multiple) - height(single)).toBe(5 * (15 + 4));
});

it("counts the visible lines of the raw apply_patch preview", () => {
  function rawPatch(count: number) {
    return block("apply_patch", {
      driver: "codex",
      input: { input: Array<string>(count).fill("+patch line").join("\n") },
    });
  }

  const single = rawPatch(1);
  const multiple = rawPatch(6);
  expect(markup(multiple).querySelector("pre.write-content")?.textContent).toBe(
    Array<string>(6).fill("+patch line").join("\n"),
  );
  expect(height(multiple) - height(single)).toBe(5 * 16);
});
