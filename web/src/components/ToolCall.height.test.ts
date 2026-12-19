import { h } from "preact";
import renderToString from "preact-render-to-string";
import { describe, expect, it, vi } from "vitest";
import { decodeStreamingAskQuestions } from "../askUserQuestion";
import {
  estimateHeight,
  toolResultCap,
  toolResultHeaderHeight,
} from "../messageHeight";
import { toolInputFixtures } from "../test-support/toolInputFixtures";
import { toolResultFixtures } from "../test-support/toolResultFixtures";
import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";
import { blockToolCall } from "../toolInput";
import type { Block, ToolResult } from "../types";
import { ToolCall, toolCallHeightSegments, toolViews } from "./ToolCall";

function toolBlock(key: string): Block {
  const { name, driver, toolServer, sample } = toolInputFixtures[key]!;
  return {
    type: "tool_use",
    itemId: "tool",
    creationOrder: 1,
    completed: true,
    text: "",
    name,
    driver,
    toolServer,
    input: sample,
    ask:
      name === "AskUserQuestion"
        ? { questions: decodeStreamingAskQuestions(sample.questions) }
        : undefined,
  };
}

function estimate(block: Block, width = 800) {
  return estimateHeight({ inset: 0, segments: segments(block) }, width);
}

function segments(block: Block, nestedCount = 0) {
  const model = toolCallHeightSegments(block, nestedCount);
  if (model === null) throw new Error("Missing tool height model");
  return model;
}

function result(content: string): ToolResult {
  return { toolUseId: "tool", content };
}

const longOutput = Array<string>(500).fill("output line").join("\n");

describe("ToolCall height", () => {
  it("counts the Read result header without counting the collapsed payload", () => {
    const read = toolBlock("claude/Read");
    const short = estimate({ ...read, result: result("one line") });
    expect(short).toBe(estimate(read) + toolResultHeaderHeight);
    expect(estimate({ ...read, result: result(longOutput) })).toBe(short);
  });

  const narrowWidth = 400;
  const wideWidth = 1_000;
  const wrappingLine = "output word ".repeat(55).trimEnd();

  function expectWrappingPane(
    block: Block,
    withText: (text: string) => Block,
    header = 0,
  ) {
    const short = withText("one line");
    const wrapped = withText(wrappingLine);
    const long = withText(wrappingLine.repeat(10));
    for (const width of [narrowWidth, wideWidth]) {
      expect(estimate(wrapped, width)).toBeGreaterThan(estimate(short, width));
      const cap = estimate(block, width) + header + toolResultCap;
      expect(estimate(wrapped, width)).toBeLessThan(cap);
      expect(estimate(long, width)).toBe(cap);
      expect(estimate(withText(longOutput), width)).toBe(cap);
    }
    expect(estimate(wrapped, narrowWidth)).toBeGreaterThan(
      estimate(wrapped, wideWidth),
    );
  }

  it("uses the registered Bash stdout for the card and its height estimate", () => {
    const block: Block = {
      ...toolBlock("claude/Bash"),
      input: { command: "echo plain" },
      result: { ...result("raw stdout"), toolResult: { stdout: "raw stdout" } },
    };
    const originalHeight = estimate(block);
    const stdout = vi
      .spyOn(toolViews["claude/Bash"]!.shell!, "stdout")
      .mockReturnValue("registered stdout\n".repeat(12));
    try {
      const markup = renderToString(h(ToolCall, blockToolCall(block)));
      expect(markup).toContain("registered stdout");
      expect(markup).not.toContain("raw stdout");
      expect(estimate({ ...block })).toBeGreaterThan(originalHeight);
    } finally {
      stdout.mockRestore();
    }
  });

  it("wraps Bash stdout and caps the result pane", () => {
    const bash = toolBlock("claude/Bash");
    expectWrappingPane(
      bash,
      (stdout) => ({
        ...bash,
        result: { ...result(stdout), toolResult: { stdout } },
      }),
      toolResultHeaderHeight,
    );
  });

  it("wraps plain tool result text and caps the result pane", () => {
    const tool = { ...toolBlock("claude/Bash"), name: "CustomTool", input: {} };
    expectWrappingPane(
      tool,
      (content) => ({ ...tool, result: result(content) }),
      toolResultHeaderHeight,
    );
  });

  it.each(["stdin", "output"] as const)(
    "wraps streaming %s and caps its pane",
    (field) => {
      const pending = { ...toolBlock("claude/Bash"), completed: false };
      expectWrappingPane(pending, (content) => ({
        ...pending,
        [field]: content,
      }));
    },
  );

  it("estimates the decoded Markdown summary in a batched Task result", () => {
    const task = toolBlock("cydo:Task");
    const withSummary = (summary: string) => ({
      ...task,
      result: result(
        JSON.stringify([
          { tid: 12, status: "completed", summary },
          { tid: 13, status: "completed", summary: "Second task finished." },
        ]),
      ),
    });
    const paragraph =
      "The child task checked the logs and recorded the outcome of the review.";
    const paragraphs = Array<string>(5).fill(paragraph).join("\n\n");
    const multiline = withSummary(paragraphs);
    for (const width of [narrowWidth, wideWidth]) {
      expect(estimate(multiline, width)).toBeGreaterThan(
        estimate(withSummary(paragraph), width),
      );
      const cap =
        estimate(task, width) + toolResultHeaderHeight + toolResultCap;
      expect(estimate(multiline, width)).toBeLessThan(cap);
      expect(
        estimate(
          withSummary(Array<string>(100).fill(paragraph).join("\n\n")),
          width,
        ),
      ).toBe(cap);
    }
    expect(estimate(multiline, narrowWidth)).toBeGreaterThan(
      estimate(multiline, wideWidth),
    );
  });

  it("counts the pretty-printed lines of an unconsumed array input field", () => {
    const task = toolBlock("cydo:Task");
    const withArray = (entries: number[]) => ({
      ...task,
      input: { ...blockToolCall(task).input, entries },
    });
    const entries = Array.from({ length: 20 }, (_, index) => index);
    for (const width of [narrowWidth, wideWidth]) {
      // The renderer puts each array entry on its own line.
      expect(estimate(withArray(entries), width)).toBeGreaterThanOrEqual(
        estimate(withArray([0]), width) + (entries.length - 1) * 16,
      );
    }
  });

  it("estimates only the header for a pending AskUserQuestion", () => {
    const ask = { ...toolBlock("cydo:AskUserQuestion"), completed: false };
    expect(segments(ask).map(({ kind }) => kind)).toEqual(["fixed"]);
  });

  it("counts the Markdown input for a pending Ask", () => {
    const ask = { ...toolBlock("cydo:Ask"), completed: false };
    const first = "First paragraph.";
    const second = "Second paragraph.";
    const withMessage = (message: string) =>
      estimate({ ...ask, input: { tid: 12, message } });

    expect(withMessage(first)).toBeGreaterThan(
      estimate({ ...ask, input: { tid: 12 } }),
    );
    expect(withMessage(`${first}\n\n${second}`)).toBeGreaterThan(
      withMessage(first),
    );
  });

  it("counts an Edit error body where a successful Edit only counts the result header", () => {
    const edit = toolBlock("claude/Edit");
    const response = result("Edit output");
    const ok = estimate({ ...edit, result: response });

    expect(ok).toBe(estimate(edit) + toolResultHeaderHeight);
    expect(
      estimate({ ...edit, result: { ...response, isError: true } }),
    ).toBeGreaterThan(ok);
  });

  describe.each([616, 648])("at %i px", (width) => {
    const lines = (count: number) =>
      Array<string>(count).fill("printf output").join("\n");

    it.each([
      ["agy/run_command", "CommandLine", {}],
      ["cydo:WaitUntil", "command", { extra: "keeps the input open" }],
    ] as const)("counts the expanded %s command", (key, field, extra) => {
      const height = (count: number) =>
        estimate(
          {
            ...toolBlock(key),
            input: { ...extra, [field]: lines(count) },
          },
          width,
        );
      expect(height(200) - height(1)).toBeGreaterThanOrEqual(199 * 18 * 0.8);
    });

    it("keeps Bash stderr uncapped alongside capped stdout", () => {
      const height = (stdoutCount: number, stderrCount: number) => {
        const stdout = lines(stdoutCount);
        return estimate(
          {
            ...toolBlock("claude/Bash"),
            result: {
              ...result(stdout),
              toolResult: { stdout, stderr: lines(stderrCount) },
            },
          },
          width,
        );
      };
      expect(height(500, 200)).toBe(height(200, 200));
      expect(height(200, 200) - height(200, 1)).toBeGreaterThan(toolResultCap);
      expect(height(200, 500) - height(200, 200)).toBeGreaterThanOrEqual(
        300 * 18 * 0.8,
      );
    });

    it("counts the displayed command from a sole unknown shell action", () => {
      const height = (count: number) =>
        estimate(
          {
            ...toolBlock("claude/Bash"),
            result: {
              ...result("Action output"),
              toolResult: {
                commandActions: [{ type: "unknown", command: lines(count) }],
              },
            },
          },
          width,
        );
      expect(height(200) - height(1)).toBeGreaterThanOrEqual(199 * 18 * 0.8);
    });

    it("adds command execution metadata outside the stdout cap", () => {
      const fixture = toolResultFixtures["codex/commandExecution"]!;
      const output = result(lines(500));
      const block = toolBlock("codex/commandExecution");
      const plain = estimate({ ...block, result: output }, width);
      const withMetadata = estimate(
        {
          ...block,
          result: { ...output, toolResult: fixture.toolResult },
        },
        width,
      );
      expect(withMetadata).toBeGreaterThan(plain);
    });

    it("adds Bash edit previews and grows with the hunk lines", () => {
      const height = (diff?: typeof bashEditDiff) =>
        estimate(
          {
            ...toolBlock("claude/Bash"),
            result: {
              ...result("Updated the files"),
              toolResult: {
                stdout: "Updated the files",
                ...(diff && { bashEditDiff: diff }),
              },
            },
          },
          width,
        );
      const diff = {
        ...bashEditDiff,
        files: [
          ...bashEditDiff.files,
          {
            filePath: "/workspace/third.txt",
            hunks: [
              {
                oldStart: 1,
                oldLines: 1,
                newStart: 1,
                newLines: 1,
                lines: ["-Before", "+After"],
              },
            ],
          },
        ],
      };
      const longer = structuredClone(diff);
      const hunk = longer.files[0]!.hunks[0]!;
      const addedLines = Array<string>(20).fill("+Added line");
      hunk.lines.push(...addedLines);
      hunk.newLines += addedLines.length;
      expect(height(diff)).toBeGreaterThan(height());
      expect(height(longer)).toBeGreaterThan(height(diff));
    });

    it("adds uncapped rows for unknown result fields", () => {
      const output = result(lines(500));
      const block = { ...toolBlock("claude/Bash"), name: "Generic", input: {} };
      const height = (count: number) =>
        estimate(
          {
            ...block,
            result: { ...output, toolResult: { trace: lines(count) } },
          },
          width,
        );
      expect(height(200) - height(1)).toBeGreaterThan(toolResultCap);
      expect(height(500) - height(200)).toBeGreaterThan(toolResultCap);
    });

    it.each(["claude/AskUserQuestion", "cydo:AskUserQuestion"])(
      "counts all four %s questions and their options",
      (key) => {
        const questions = ["Persistence", "Runtime", "Testing", "Rollout"].map(
          (header) => ({
            header,
            question: `Which ${header.toLowerCase()} strategy should I use?`,
            options: [
              "Keep existing",
              "Add a migration",
              "Replace the component",
              "Defer the change",
            ].map((label) => ({
              label,
              description:
                "Preserves the current settings and keeps the remaining work confined to the service that already owns it.",
            })),
            multiSelect: false,
          }),
        );
        const height = (count: number) => {
          const selected = questions.slice(0, count);
          return estimate(
            {
              ...toolBlock(key),
              input: { questions: selected },
              ask: {
                questions: selected,
                answers: selected.map(() => ({ joined: "Keep existing" })),
              },
              result: result("The user answered the questions."),
            },
            width,
          );
        };
        expect(height(4)).toBeGreaterThanOrEqual(1673 * 0.8);
        expect(height(4) - height(1)).toBeGreaterThan(300);
      },
    );

    it("counts all eighteen TodoWrite items", () => {
      const height = (count: number) =>
        estimate(
          {
            ...toolBlock("claude/TodoWrite"),
            input: {
              todos: Array.from({ length: count }, (_, index) => ({
                status: "pending",
                content: `Step ${index + 1}: Review inputs and validate the expected output for this workflow.`,
              })),
            },
            result: result("Todos have been modified successfully."),
          },
          width,
        );
      expect(height(18)).toBeGreaterThanOrEqual(456 * 0.8);
      expect(height(18) - height(1)).toBeGreaterThan(300);
    });
  });

  it("reuses the base segments and varies only the nested allowance", () => {
    const bash = toolBlock("claude/Bash");
    const base = segments(bash);
    expect(toolCallHeightSegments(bash, 0)).toBe(base);

    const one = segments(bash, 1);
    const many = segments(bash, 20);
    for (const segments of [one, many]) {
      expect(segments).toHaveLength(base.length + 1);
      base.forEach((segment, index) => {
        expect(segments[index]).toBe(segment);
      });
    }
    const height = (segments: typeof base) =>
      estimateHeight({ inset: 0, segments }, 800, 600);

    expect(height(one)).toBeGreaterThan(height(base));
    expect(height(many)).toBeGreaterThan(height(one));
    expect(height(many) - height(base)).toBeLessThanOrEqual(300 + 16);
  });

  it("includes the capped nested segment before the parent input completes", () => {
    const block = toolBlock("copilot/task");
    const pending = { ...block, completed: false };
    const nested = segments(pending, 2);

    expect(nested).toHaveLength(segments(pending).length + 1);
    expect(nested.at(-1)).toMatchObject({
      kind: "capped",
      cap: "half-viewport",
    });
    expect(nested.at(-1)).toEqual(segments(block, 2).at(-1));
  });
});
