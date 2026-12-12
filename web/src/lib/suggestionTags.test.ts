import { createIncremarkParser } from "@incremark/core";
import { SuggestionMarkedAstBuilder } from "./markdownParser";
import { readFileSync } from "node:fs";
import { expect, it } from "vitest";
import {
  extractSuggestionTags,
  stripSuggestionTags,
  suggestionsForBlock,
} from "./suggestionTags";

const fixtures = JSON.parse(
  readFileSync(
    new URL("../../../tests/fixtures/suggestion-tags.json", import.meta.url),
    "utf8",
  ),
) as { input: string; stripped: string; extracted: string[] }[];

it.each(fixtures)(
  "agrees on source scanning and rendered bodies in $input",
  ({ input, stripped, extracted }) => {
    const parser = createIncremarkParser({
      astBuilder: SuggestionMarkedAstBuilder,
      gfm: true,
      breaks: true,
    } as Parameters<typeof createIncremarkParser>[0]);
    const { ast } = parser.append(input.replace(/\r\n?/g, "\n"));
    const rendered = ast.children.flatMap((block) =>
      Array.from(suggestionsForBlock(block).pairs.values(), ({ body }) => body),
    );
    expect(stripSuggestionTags(input)).toBe(stripped);
    expect(extractSuggestionTags(input)).toEqual(extracted);
    expect(rendered).toEqual(extracted);
  },
);

it("scans deeply nested list prefixes without backtracking", () => {
  const prefix = "-    ".repeat(24);
  const input = prefix + "Try <suggestion>run it</suggestion>.";
  const start = performance.now();
  expect(stripSuggestionTags(input)).toBe(prefix + "Try run it.");
  expect(extractSuggestionTags(input)).toEqual(["run it"]);
  expect(performance.now() - start).toBeLessThan(1000);
});
