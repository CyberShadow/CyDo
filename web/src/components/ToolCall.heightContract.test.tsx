// @vitest-environment jsdom
import { render as renderToString } from "preact-render-to-string";
import { expect, it } from "vitest";
import { createElement, type ComponentType } from "preact";
import {
  estimateHeight,
  messageInset,
  proseStyle,
  toolResultHeaderHeight,
  type Segment,
} from "../messageHeight";
import { withTaskLinks } from "../test-support/taskLinks";
import {
  inputBlocks,
  onViewFile,
  resultBlocks,
  toolHeightFixtureTrees,
} from "../test-support/toolHeightFixtures";
import { opencodeMultiFilePatch } from "../test-support/toolInputFixtures";
import { opencodeEditResult } from "../test-support/toolResultFixtures";
import { blockToolCall } from "../toolInput";
import { extractResultText } from "../toolResultFields";
import type { Block } from "../types";
import { CopyButton } from "./CopyButton";
import { Markdown } from "./Markdown";
import {
  ToolCall,
  ToolCallLabel,
  toolCallHeightSegments,
  toolHeightRegistry,
  toolResultView,
  toolViews,
  walkToolTree,
} from "./ToolCall";

function hasHeight(segments: readonly Segment[]): boolean {
  return estimateHeight({ inset: 0, segments }, 648, 900) > 0;
}

it("walks the input and result fixtures through every registered component", () => {
  expect(Object.keys(inputBlocks).sort()).toEqual(
    Object.keys(toolViews)
      .filter((key) => toolViews[key]!.input !== undefined)
      .sort(),
  );
  const visited = new Set<unknown>();
  const context = {
    style: proseStyle,
    visitComponent: (component: unknown) => visited.add(component),
  };
  const root = document.createElement("div");

  for (const {
    key,
    body,
    subtitle,
    hasResultContent,
  } of toolHeightFixtureTrees()) {
    if (hasResultContent !== undefined)
      expect(hasResultContent, key).toBe(true);
    const segments = walkToolTree(body, context);
    expect(segments, key).not.toBeNull();
    root.innerHTML = renderToString(withTaskLinks(body));
    if (key !== "copy chrome" && root.textContent.trim())
      expect(hasHeight(segments!), key).toBe(true);
    walkToolTree(subtitle, context);
  }

  // The header label is outside both view bodies. Copy chrome is sized
  // separately from the contents of the preformatted leaf that owns it.
  expect(
    hasHeight(
      walkToolTree(<ToolCallLabel name="Task" toolServer="cydo" />, context)!,
    ),
  ).toBe(true);
  expect(walkToolTree(<CopyButton text="Copy me" />, context)).toEqual([]);

  expect(
    [...toolHeightRegistry.keys()].filter(
      (component) => !visited.has(component),
    ),
  ).toEqual([]);
});

it("counts each registered leaf in isolation at a fixed width", () => {
  // Model each occurrence alone, then count the tallest fixture for each component.
  const heights = new Map<unknown, number>();
  for (const { body, subtitle } of toolHeightFixtureTrees()) {
    const context = {
      style: proseStyle,
      visitComponent(component: unknown, props: Record<string, unknown>) {
        const entry = toolHeightRegistry.get(component)!;
        if ("transparent" in entry) return;
        const node = createElement(
          component as ComponentType<Record<string, unknown>>,
          props,
        );
        const segments = walkToolTree(node, { style: proseStyle });
        expect(segments).not.toBeNull();
        const height = estimateHeight(
          { inset: 0, segments: segments! },
          648,
          900,
        );
        heights.set(component, Math.max(height, heights.get(component) ?? 0));
      },
    };
    walkToolTree(body, context);
    walkToolTree(subtitle, context);
  }
  const counts = Object.fromEntries(
    [...toolHeightRegistry].flatMap(([component, entry]) =>
      "transparent" in entry
        ? []
        : [
            [
              component === Markdown
                ? "Markdown"
                : (component as ComponentType).name,
              heights.get(component),
            ],
          ],
    ),
  );
  expect(counts).toMatchInlineSnapshot(`
    {
      "AgentResult": 54,
      "ApplyPatchChanges": 82,
      "ApplyPatchFallback": 48,
      "AskUserQuestionInput": 139,
      "CodePre": 89,
      "CodexAgentStatesResult": 57,
      "ContextDisclosure": 23,
      "CopyButton": 0,
      "CydoLogo": 0,
      "DiffResult": 120,
      "DiffWithToggle": 120,
      "EditInput": 70,
      "ExecInput": 16,
      "FileChangePathDisplay": 24,
      "FileChangeRow": 2378,
      "FileContentPreview": 16,
      "FileDiffPreview": 2282,
      "Markdown": 24,
      "PathDisplay": 24,
      "ReadResult": 41,
      "ResultImages": 180,
      "ResultPre": 49,
      "ShellCommandInput": 16,
      "SmartResultPre": 65,
      "TaskIdentity": 16,
      "TaskLink": 26,
      "TaskLinkCaption": 55,
      "TaskResultMarkdown": 15,
      "TaskSpecsInput": 86,
      "ToolCallLabel": 24,
      "ViewFileButton": 0,
    }
  `);
});

it.each(Object.entries(inputBlocks))(
  "%s counts tool result headers only when the renderer shows one",
  (key, block) => {
    const root = document.createElement("div");
    const fixtures = [
      { toolUseId: key, content: [] },
      { toolUseId: key, content: "" },
      resultBlocks[key]?.result ?? { toolUseId: key, content: "Sample result" },
    ];

    for (const result of fixtures) {
      const completed = { ...block, result };
      root.innerHTML = renderToString(
        withTaskLinks(
          <ToolCall {...blockToolCall(completed)} onViewFile={onViewFile} />,
        ),
      );
      const header = root.querySelector(".tool-result-header");
      const segments = toolCallHeightSegments(completed, 0);
      expect(segments).not.toBeNull();
      expect(
        segments!.some(
          (segment) =>
            segment.kind === "fixed" && segment.px === toolResultHeaderHeight,
        ),
        JSON.stringify(result),
      ).toBe(header !== null);
    }
  },
);

it.each([
  {
    label: "Bash stdout",
    key: "claude/Bash",
    field: "stdout",
    selector: ".tool-result-container",
    capped: true,
  },
  {
    label: "Bash stderr",
    key: "claude/Bash",
    field: "stderr",
    selector: ".tool-result-section",
    capped: false,
  },
  {
    label: "collapsed Read output",
    key: "claude/Read",
    field: null,
    selector: null,
    capped: false,
  },
])(
  "tracks rendered height growth for $label",
  ({ key, field, selector, capped }) => {
    const block = inputBlocks[key]!;
    const root = document.createElement("div");

    function measure(lineCount: number) {
      const text = [
        "output",
        ...Array.from(
          { length: lineCount },
          (_, index) => `heightmarker${index}`,
        ),
      ].join("\n");
      const result = {
        toolUseId: key,
        content: field === "stderr" ? "stdout text" : text,
        toolResult: field
          ? { stdout: "stdout text", [field]: text }
          : undefined,
      };
      const completed = { ...block, result };
      root.innerHTML = renderToString(
        withTaskLinks(
          <ToolCall {...blockToolCall(completed)} onViewFile={onViewFile} />,
        ),
      );
      if (lineCount && selector) {
        expect(root.querySelector(selector)?.textContent).toContain(
          `heightmarker${lineCount - 1}`,
        );
        if (!capped)
          expect(
            root.querySelector(".tool-result-container")?.textContent,
          ).not.toContain("heightmarker0");
      } else {
        expect(root.textContent).not.toContain("heightmarker0");
      }

      const segments = toolCallHeightSegments(completed, 0);
      if (segments === null) throw new Error("Missing tool height model");
      return estimateHeight({ inset: messageInset, segments }, 648, 900);
    }

    const base = measure(0);
    const first = measure(60);
    const second = measure(120);
    if (!selector) {
      expect(first).toBe(base);
      expect(second).toBe(base);
    } else if (capped) {
      expect(first - base).toBeGreaterThanOrEqual(150);
      expect(second).toBe(first);
    } else {
      expect(first - base).toBeGreaterThanOrEqual(360);
      expect(second - first).toBeGreaterThanOrEqual(360);
    }
  },
);

it("accounts for the field block inset when Claude TaskOutput wraps", () => {
  const output = "first line";
  const call = blockToolCall({
    ...inputBlocks["claude/TaskOutput"]!,
    result: {
      toolUseId: "claude/TaskOutput",
      content: output,
      toolResult: { retrieval_status: "complete", task: { output } },
    },
  });
  const { body } = toolResultView(call, {
    semantic: null,
    localFileAccess: null,
    onViewFile,
  });
  const root = document.createElement("div");
  root.innerHTML = renderToString(withTaskLinks(body));
  expect(
    root.querySelector("pre.tool-result.field-value-block")?.textContent,
  ).toBe(output);

  const segments = walkToolTree(body)!;
  const model = { inset: 0, segments };
  expect(estimateHeight(model, 100) - estimateHeight(model, 648)).toBe(16);
});

function renderToolHeightFixture(block: Block) {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    withTaskLinks(
      <ToolCall {...blockToolCall(block)} onViewFile={onViewFile} />,
    ),
  );
  const segments = toolCallHeightSegments(block, 0);
  if (!segments) throw new Error("Missing tool height model");
  return {
    root,
    height: estimateHeight({ inset: messageInset, segments }, 648),
  };
}

const extraLines = Array.from({ length: 5 }, (_, i) => `extra line ${i}`);

it.each([
  [
    "read",
    "path",
    ".tool-subtitle-path",
    "nested-directory/".repeat(20) + "notes.txt",
  ],
  [
    "glob",
    "pattern",
    ".tool-subtitle-pattern",
    "**/nested-".repeat(20) + "*.txt",
  ],
  [
    "grep",
    "pattern",
    ".tool-subtitle-pattern",
    "search phrase ".repeat(20).trim(),
  ],
  ["skill", "id", ".tool-subtitle", "sample-skill-".repeat(20) + "notes"],
  [
    "webfetch",
    "url",
    ".tool-subtitle",
    "https://example.com/" + "section/".repeat(20) + "notes",
  ],
  ["websearch", "query", ".tool-subtitle", "search phrase ".repeat(20).trim()],
])(
  "keeps subtitle-only OpenCode %s rows at the header height",
  (key, field, selector, text) => {
    const block = inputBlocks[`opencode/${key}`]!;
    const short = renderToolHeightFixture(block);
    const long = renderToolHeightFixture({
      ...block,
      input: { ...block.input, [field]: text },
    });
    expect(short.root.querySelector(selector)?.textContent).toBe(
      block.input[field],
    );
    expect(long.root.querySelector(selector)?.textContent).toBe(text);
    expect(long.root.querySelector(".tool-input-formatted")).toBeNull();
    expect(long.height).toBe(short.height);
  },
);

it.each([
  ["write preview", "write", "content", "pre.write-content", "\n"],
  ["old edit fragment", "edit", "oldString", ".diff-removed", "\n"],
  ["new edit fragment", "edit", "newString", ".diff-added", "\n"],
  ["shell command", "shell", "command", "pre.write-content", "\n"],
  ["Code Mode script", "execute", "code", "pre.write-content", "\n"],
  ["subagent prompt", "subagent", "prompt", ".tool-input-formatted p", "\n\n"],
])(
  "grows the default OpenCode %s with its content",
  (_, key, field, selector, separator) => {
    const block = inputBlocks[`opencode/${key}`]!;
    const short = renderToolHeightFixture(block);
    const long = renderToolHeightFixture({
      ...block,
      input: {
        ...block.input,
        [field]: [block.input[field], ...extraLines].join(separator),
      },
    });
    const previewText = (root: HTMLElement) =>
      [...root.querySelectorAll(selector)]
        .map((node) => node.textContent)
        .join("\n");
    expect(previewText(short.root)).toContain(block.input[field]);
    expect(previewText(long.root)).toContain(extraLines.at(-1));
    expect(long.root.querySelector(".tool-header")?.textContent).toBe(
      short.root.querySelector(".tool-header")?.textContent,
    );
    expect(long.height).toBeGreaterThan(short.height);
  },
);

it("grows the default OpenCode single-file patch preview with added lines", () => {
  const block = inputBlocks["opencode/patch"]!;
  const patchText = (block.input.patchText as string).replace(
    "*** End Patch",
    [...extraLines.map((line) => `+${line}`), "*** End Patch"].join("\n"),
  );
  const short = renderToolHeightFixture(block);
  const long = renderToolHeightFixture({ ...block, input: { patchText } });
  expect(short.root.querySelector("pre.write-content")?.textContent).toContain(
    "+sample patch content",
  );
  expect(long.root.querySelector("pre.write-content")?.textContent).toContain(
    `+${extraLines.at(-1)}`,
  );
  expect(long.root.querySelector(".tool-header")?.textContent).toBe(
    short.root.querySelector(".tool-header")?.textContent,
  );
  expect(long.height).toBeGreaterThan(short.height);
});

it("counts the recorded patch preview for a successful OpenCode edit", () => {
  const block = {
    ...inputBlocks["opencode/edit"]!,
    result: { toolUseId: "opencode/edit", ...opencodeEditResult },
  };
  const { root, height } = renderToolHeightFixture(block);
  expect(root.querySelector("pre.write-content")?.textContent).toBe(
    opencodeEditResult.toolResult.files[0]!.patch,
  );
  const file = opencodeEditResult.toolResult.files[0]!;
  const patch = file.patch
    .replace("@@ -1,1 +1,1 @@", "@@ -1,1 +1,6 @@")
    .replace(
      "+hello opencode\n\\ No newline at end of file",
      [
        "+hello opencode",
        ...extraLines.map((line) => `+${line}`),
        "\\ No newline at end of file",
      ].join("\n"),
    );
  const long = renderToolHeightFixture({
    ...block,
    result: {
      ...block.result,
      toolResult: {
        ...opencodeEditResult.toolResult,
        files: [{ ...file, patch, additions: 6 }],
      },
    },
  });
  expect(long.root.querySelector("pre.write-content")?.textContent).toBe(patch);
  expect(long.height).toBeGreaterThan(height);
});

it("counts both OpenCode patch previews and the file-list rows", () => {
  const { add, move, patchText } = opencodeMultiFilePatch;
  const { root, height } = renderToolHeightFixture({
    ...inputBlocks["opencode/patch"]!,
    input: { patchText },
  });

  const paths = (root: HTMLElement) =>
    [
      ...root.querySelectorAll(
        ".tool-input-formatted button.tool-subtitle-path",
      ),
    ].map((button) => button.textContent);
  const previews = (root: HTMLElement) =>
    [...root.querySelectorAll(".filechange-list pre")].map(
      (preview) => preview.textContent,
    );
  expect(paths(root)).toEqual(["new.txt", "after.txt"]);
  expect(previews(root)).toEqual([add, move]);
  expect(height).toMatchInlineSnapshot(`386`);

  for (const section of [add, move]) {
    const extended = [section, ...extraLines.map((line) => `+${line}`)].join(
      "\n",
    );
    const long = renderToolHeightFixture({
      ...inputBlocks["opencode/patch"]!,
      input: { patchText: patchText.replace(section, extended) },
    });
    expect(paths(long.root)).toEqual(paths(root));
    expect(previews(long.root)).toEqual(
      [add, move].map((preview) => (preview === section ? extended : preview)),
    );
    expect(long.height, section).toBeGreaterThan(height);
  }
});

it("counts the OpenCode patch source when section parsing fails", () => {
  const patchText =
    "*** Begin Patch\n*** Update File: invalid.txt\n@@ heading\n*** End Patch";
  const { root, height } = renderToolHeightFixture({
    ...inputBlocks["opencode/patch"]!,
    input: { patchText },
  });
  expect(root.querySelector(".filechange-list")).toBeNull();
  expect(root.querySelector("pre.write-content")?.textContent).toBe(patchText);
  const extended = patchText.replace(
    "*** End Patch",
    [...extraLines, "*** End Patch"].join("\n"),
  );
  const long = renderToolHeightFixture({
    ...inputBlocks["opencode/patch"]!,
    input: { patchText: extended },
  });
  expect(long.root.querySelector(".filechange-list")).toBeNull();
  expect(long.root.querySelector("pre.write-content")?.textContent).toBe(
    extended,
  );
  expect(long.height).toBeGreaterThan(height);
});

it("counts OpenCode todos only when their input opens by default", () => {
  const block = inputBlocks["opencode/todowrite"]!;
  const todos = block.input.todos as {
    content: string;
    status: string;
    priority: string;
  }[];
  const moreTodos = [
    ...todos,
    ...extraLines.map((content) => ({ ...todos[0]!, content })),
  ];
  function measure(items: typeof todos, open: boolean) {
    const { root, height } = renderToolHeightFixture({
      ...block,
      input: { todos: items, ...(open ? { extra: "extra value" } : {}) },
    });
    const body = root.querySelector(".field-value-block");
    if (open) expect(body?.textContent).toBe(JSON.stringify(items, null, 2));
    else expect(body).toBeNull();
    return height;
  }

  expect(measure(moreTodos, false)).toBe(measure(todos, false));
  expect(measure(moreTodos, true)).toBeGreaterThan(measure(todos, true));
});

const nativeRead = resultBlocks["opencode/read"]!;
const readPath = "/workspace/instruction-fixture/data.txt";
const readHeader = `Read file ${readPath}, lines 1-1`;
const readSource = "1: Contents of the child instruction fixture.\n";

function measureNativeRead(content: NonNullable<Block["result"]>["content"]) {
  const block = {
    ...nativeRead,
    input: { path: readPath },
    result: { ...nativeRead.result!, content },
  };
  const { root, height } = renderToolHeightFixture(block);
  expect(root.querySelector(".tool-result-header")).not.toBeNull();
  expect(root.querySelector(".tool-result-container")).toBeNull();

  // The production row estimator sizes the collapsed success result. Use
  // the result body's height model for contributions visible after opening it.
  const { body } = toolResultView(blockToolCall(block), {
    semantic: null,
    localFileAccess: null,
    onViewFile,
  });
  root.innerHTML = renderToString(withTaskLinks(body));
  const segments = walkToolTree(body);
  if (!segments) throw new Error("Missing OpenCode read result height model");
  return {
    root,
    expanded: estimateHeight({ inset: 0, segments }, 648),
    collapsed: height,
  };
}

it("keeps native OpenCode read rows out of the default collapsed height", () => {
  const single = measureNativeRead(`${readHeader}\n${readSource}`);
  const multiple = measureNativeRead(
    [
      `Read file ${readPath}, lines 1-10\n`,
      ...Array.from(
        { length: 10 },
        (_, index) => `${index + 1}: file contents\n`,
      ),
    ].join(""),
  );
  expect(single.root.querySelectorAll("pre .line-number")).toHaveLength(1);
  expect(multiple.root.querySelectorAll("pre .line-number")).toHaveLength(10);
  expect(multiple.expanded - single.expanded).toBe(9 * 16);
  expect(multiple.collapsed).toBe(single.collapsed);
});

const pagination = "[Output truncated. Continue reading with offset: 2]";

it.each([
  {
    label: "range header",
    content: `Read file /${"workspace/".repeat(25)}data.txt, lines 1-1\n${readSource}`,
    selector: ".text-content:first-child",
    text: "workspace/".repeat(25),
  },
  {
    label: "pagination footer",
    content: `${readHeader}\n${readSource}${pagination}`,
    selector: ".text-content:last-child",
    text: pagination,
  },
  {
    label: "accompanying image",
    content: [
      { type: "text", text: `${readHeader}\n${readSource}` },
      { type: "image", media_type: "image/png", data: "aW1hZ2U=" },
    ] satisfies NonNullable<Block["result"]>["content"],
    selector: ".tool-result-images img",
  },
])(
  "counts the OpenCode read $label after opening the result",
  ({ content, selector, text }) => {
    const short = measureNativeRead(`${readHeader}\n${readSource}`);
    const long = measureNativeRead(content);
    expect(short.root.querySelector("pre")?.textContent).toBe(readSource);
    expect(long.root.querySelector("pre")?.textContent).toBe(readSource);
    if (text) {
      expect(long.root.querySelector(selector)?.textContent).toContain(text);
      expect(short.root.textContent).not.toContain(text);
    } else {
      expect(long.root.querySelector(selector)?.getAttribute("src")).toBe(
        "data:image/png;base64,aW1hZ2U=",
      );
      expect(short.root.querySelector(selector)).toBeNull();
    }
    expect(long.expanded).toBeGreaterThan(short.expanded);
    expect(long.collapsed).toBe(short.collapsed);
  },
);

it("counts a failed OpenCode read message in the default row height", () => {
  const block = inputBlocks["opencode/read"]!;
  const error = "File not found: nonexistent-file-for-fixture.txt";
  function measure(content: string) {
    const { root, height } = renderToolHeightFixture({
      ...block,
      result: { toolUseId: block.itemId, isError: true, content },
    });
    expect(root.querySelector("pre.tool-result.error")?.textContent).toBe(
      content,
    );
    return height;
  }
  expect(measure([error, ...extraLines].join("\n"))).toBeGreaterThan(
    measure(error),
  );
});

it.each([
  [
    "opencode/webfetch",
    ".tool-result-blocks a",
    "https://example.com/next",
    "\n\n",
  ],
  ["OpenCode raw fetch", "pre.tool-result", null, "\n"],
  [
    "opencode/websearch",
    ".tool-result-blocks a",
    "https://example.com/hit",
    "\n\n",
  ],
  ["opencode/shell", "pre.tool-result", null, "\n"],
  ["OpenCode background shell", "pre.tool-result", null, "\n"],
])("caps the visible %s result height", (key, selector, href, separator) => {
  const fixture = resultBlocks[key]!;
  const text = extractResultText(fixture.result!.content)!;
  const root = document.createElement("div");

  function measure(lineCount: number) {
    const block = {
      ...fixture,
      result: {
        ...fixture.result!,
        content: [
          text,
          ...Array.from({ length: lineCount }, () => "More output"),
        ].join(separator),
      },
    };
    root.innerHTML = renderToString(
      withTaskLinks(
        <ToolCall {...blockToolCall(block)} onViewFile={onViewFile} />,
      ),
    );
    const result = root.querySelector(".tool-result-container")!;
    const content = result.querySelector(selector);
    expect(content).not.toBeNull();
    if (href) expect(content!.getAttribute("href")).toBe(href);
    else expect(content!.textContent).toContain(text);
    if (lineCount) expect(result.textContent).toContain("More output");
    const segments = toolCallHeightSegments(block, 0);
    expect(segments).not.toBeNull();
    return estimateHeight({ inset: messageInset, segments: segments! }, 648);
  }

  const short = measure(0);
  const long = measure(60);
  expect(long - short).toBeGreaterThan(150);
  expect(measure(120)).toBe(long);
});
