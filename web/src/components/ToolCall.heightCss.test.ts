import { expect, it } from "vitest";
import { estimateHeight, proseStyle } from "../messageHeight";
import styles from "../styles.css?raw";
import {
  inputBlocks,
  toolHeightFixtureTrees,
} from "../test-support/toolHeightFixtures";
import {
  toolCallHeightSegments,
  toolHostLayout,
  walkToolTree,
} from "./ToolCall";

// Split only at the selector's top level. Commas and combinators inside
// functional pseudo-classes and attribute selectors do not change its subject.
function splitSelector(selector: string, separator: RegExp): string[] {
  const parts: string[] = [];
  let depth = 0;
  let start = 0;
  for (const token of selector.matchAll(/"[^"]*"|'[^']*'|[()[\],>+~\s]/g)) {
    if (token[0] === "(" || token[0] === "[") depth++;
    else if (token[0] === ")" || token[0] === "]") depth--;
    else if (depth === 0 && separator.test(token[0])) {
      const part = selector.slice(start, token.index).trim();
      if (part) parts.push(part);
      start = token.index + 1;
    }
  }
  const last = selector.slice(start).trim();
  if (last) parts.push(last);
  return parts;
}

const relevantRules = [
  ...styles.replace(/\/\*[\s\S]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g),
].flatMap(([, selectors, declarations]) => {
  const layout = Object.fromEntries(
    [
      ...declarations!.matchAll(
        /(?:^|;)\s*(display|flex-wrap|max-height|white-space|overflow(?:-[xy]|-wrap)?|text-overflow):\s*([^;]+)/g,
      ),
    ].map(([, property, value]) => [property!, value!.trim()]),
  );
  return splitSelector(selectors!, /,/).map((selector) => ({
    selector: selector.replace(/\s+/g, " "),
    layout,
    maxHeight: layout["max-height"],
    whiteSpace: layout["white-space"],
  }));
});

it("matches standalone box caps and whitespace for modelled host classes", () => {
  for (const [className, layout] of Object.entries(toolHostLayout)) {
    const rules = relevantRules.filter(
      (rule) => rule.selector === `.${className}`,
    );
    const height = rules
      .map((rule) => rule.maxHeight)
      .filter(Boolean)
      .at(-1);
    expect(
      layout.cap === undefined
        ? undefined
        : `${layout.cap + (layout.chrome ?? 0)}px`,
      className,
    ).toBe(height);
    const space = rules
      .map((rule) => rule.whiteSpace)
      .filter(Boolean)
      .at(-1);
    expect(Boolean(layout.nowrap), className).toBe(
      space === "pre" || space === "nowrap",
    );
  }
  for (const selector of [
    ".tool-result-container .tool-result",
    ".tool-result-container .tool-result-blocks",
  ])
    expect(
      relevantRules.find((rule) => rule.selector === selector)?.maxHeight,
    ).toBe("none");
});

it("tracks height-sensitive CSS on subjects visited by the fixture walks", () => {
  const tags = new Set<string>();
  const classes = new Set<string>();
  const context = {
    style: proseStyle,
    visitHost(tag: string, names: readonly string[]) {
      tags.add(tag);
      for (const name of names) classes.add(name);
    },
  };
  for (const { body, subtitle } of toolHeightFixtureTrees()) {
    walkToolTree(body, context);
    walkToolTree(subtitle, context);
  }

  const classNames = (compound: string) =>
    [...compound.matchAll(/\.([\w-]+)/g)].map((match) => match[1]!);
  const knownContext = (compound: string) =>
    classNames(compound).some((name) => classes.has(name));

  const matches = relevantRules.filter(({ selector, layout }) => {
    if (Object.keys(layout).length === 0) return false;
    const compounds = splitSelector(selector, /[>+~\s]/);
    const subject = compounds.pop()!;
    const tag = /^[a-z][\w-]*/i.exec(subject)?.[0];
    if (knownContext(subject)) return true;
    if (classNames(subject).length > 0) return false;
    // Unqualified tag and universal subjects in contextual rules only
    // apply to this walk if that context occurs in the tool tree.
    if (compounds.length > 0 && !compounds.some(knownContext)) return false;
    return tag ? tags.has(tag) : subject === "*";
  });

  // Contextual exceptions stay pinned to their full selectors. Expanded
  // headers wrap, the result container owns the cap of its nested results,
  // and permission/dialog rules apply outside the tool-body context.
  expect(
    matches.map(
      ({ selector, layout }) =>
        `${selector} { ${Object.entries(layout)
          .map(([property, value]) => `${property}: ${value}`)
          .join("; ")} }`,
    ),
  ).toMatchInlineSnapshot(`
    [
      ".undo-menu-paths .tool-subtitle-path { display: block; white-space: normal; overflow-wrap: anywhere }",
      ".context-disclosure summary { overflow: hidden; text-overflow: ellipsis; white-space: nowrap }",
      ".tool-subtitle { overflow: hidden; text-overflow: ellipsis; white-space: nowrap }",
      ".tool-subtitle-path { display: flex; overflow: hidden; white-space: nowrap }",
      ".tool-path-prefix { overflow: hidden; text-overflow: ellipsis }",
      ".tool-path-leaf { overflow: hidden; text-overflow: ellipsis }",
      ".tool-path-wrap { display: flex; overflow: hidden }",
      ".tool-subtitle-pattern { overflow: hidden; text-overflow: ellipsis; white-space: nowrap }",
      ".tool-subtitle-tags { overflow: hidden; text-overflow: ellipsis; white-space: nowrap }",
      ".tool-subtitle-tags > .tool-subtitle-tag { display: inline-block }",
      ":is(.tool-header[aria-expanded="true"], .permission-prompt-tool-details) .tool-subtitle-tags { display: contents }",
      ".tool-header[aria-expanded="true"]:has(> .tool-subtitle-tags) { flex-wrap: wrap }",
      ":is( .tool-header[aria-expanded="true"], .task-waiting-header, .permission-prompt-tool-details ) :is( .tool-subtitle, .tool-subtitle-pattern, .tool-subtitle-path, .tool-subtitle-tag, .tool-path-prefix, .tool-path-leaf, .tool-path-wrap ) { overflow: visible; text-overflow: clip; white-space: pre-wrap; overflow-wrap: anywhere }",
      ":is(.tool-header[aria-expanded="true"], .permission-prompt-tool-details) .tool-subtitle-path { display: block }",
      ".tool-result-container { max-height: 400px; overflow-y: auto }",
      ".tool-result { white-space: pre-wrap; max-height: 400px; overflow-y: auto }",
      ".tool-result-container .tool-result { max-height: none; overflow-y: visible }",
      ".tool-result-blocks { max-height: 400px; overflow-y: auto }",
      ".tool-result-container .tool-result-blocks { max-height: none; overflow-y: visible }",
      ".web-search-links { display: flex; flex-wrap: wrap }",
      ".web-search-link { display: inline-block; white-space: nowrap; overflow: hidden; text-overflow: ellipsis }",
      ".tool-waiting .tool-result-container { display: grid }",
      ".markdown pre:not(.write-content, .markdown-source, .tool-result) { overflow-x: auto }",
      ".tool-result-section .cydo-task-spec .field-value { white-space: pre-wrap }",
      ".field-value-block { white-space: pre-wrap }",
      ".filechange-list { display: flex }",
      ".filechange-meta { display: flex; flex-wrap: wrap }",
      ".diff-view { white-space: pre-wrap }",
      ".write-content { white-space: pre-wrap }",
      ".todo-item { display: flex }",
      ".todo-status { display: flex }",
      ".ask-options { display: flex }",
      ".agent-dialog-form .ask-option-label { white-space: break-spaces }",
      ".cydo-task-spec-header { display: flex }",
      ".task-link { white-space: nowrap }",
      ".task-link { display: flex }",
      ".markdown-task-reference > .task-link { display: inline-flex }",
      ".resource-task-notice-text > .task-link { display: inline-flex }",
      ".system-user-heading-with-chip > .task-link { display: grid; white-space: nowrap }",
      ".permission-prompt-tool-details .tool-subtitle { white-space: pre-wrap; overflow-wrap: anywhere }",
      ".permission-prompt-input > .tool-input-formatted:empty { display: none }",
      ".tool-input-field:has(> .tool-path-wrap) { display: flex }",
    ]
  `);
});

it("models nested agent messages with their separate viewport cap", () => {
  expect(
    relevantRules
      .filter(({ selector }) => selector === ".sub-agent-messages")
      .map(({ layout }) => layout),
  ).toEqual([{ "max-height": "50vh", "overflow-y": "auto" }]);

  const block = { ...inputBlocks["claude/Agent"]!, completed: true };
  for (const viewport of [720, 1120]) {
    const measure = (count: number) =>
      estimateHeight(
        { inset: 0, segments: toolCallHeightSegments(block, count)! },
        648,
        viewport,
      );
    expect(measure(1) - measure(0)).toBe(134);
    expect(measure(20) - measure(0)).toBe(viewport / 2 + 16);
  }
});
