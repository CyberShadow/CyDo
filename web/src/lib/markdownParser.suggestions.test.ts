import { createIncremarkParser, type MarkedAstBuilder } from "@incremark/core";
import { expect, it } from "vitest";
import {
  CydoMarkedAstBuilder,
  SuggestionMarkedAstBuilder,
} from "./markdownParser";
import { suggestionsForBlock } from "./suggestionTags";

function parser(astBuilder: typeof MarkedAstBuilder) {
  return createIncremarkParser({
    gfm: true,
    breaks: true,
    astBuilder,
  } as Parameters<typeof createIncremarkParser>[0]);
}

it("parses tagged grammar intersections and all character-sized updates", () => {
  const chip = "<suggestion>do it</suggestion>";
  const blockFrames = [
    "{X}",
    " #{X}",
    "# {X}\nsecond",
    "{X}\n---",
    "{X}\n===",
    "> {X}\ncontinued",
    "- {X}\ncontinuation",
    "{X}\n\n- y",
    "  - before\n\t{X}",
    "9. {X}\n\n10. second",
    "a | b\n--|--\ny | {X}",
    "a | b\n--|--\ny | {X}\n  continuation",
    "A paragraph\n[^a]: {X}\n    second line",
    "[^a]:\n    {X}\n\n    second paragraph",
    "[^a]: {X}\n    | A | B |\n    |--|--|",
    ":::note\nplain\n:::\n{X}",
    ":::note\nplain\n:::\n{X}\n---",
    ":::note\nplain\n:::\n{X}\n===",
    ":::note\nplain\n:::\n[^a]: {X}\n  continuation",
    ":::note\n{X}\n:::\n    after",
    ":::note\nplain\n:::\n\t{X}\n\n...",
    ":::note\n{X}\n:::\nAfter\n:::note\nNext\n:::\nAgain",
    ":::note\n{X}\n:::   \n   ",
    "<details>\n\n{X}\n\n</details>",
    ":::note\n<details>\n\n{X}\n\n</details>\n:::",
    "```\n{X}\n```",
    "---\nname: {X}\n---",
    "...\n\t\n{X}",
    "{X}\n[ref]: /a\n\n[ref]",
    "\ttext\n{X}",
    "A\n    {X}\nB",
    "A\n\t{X}\nB",
    "A\n   \t{X}\nB",
    "{X}\n[^x]: end",
    "{X}\n[^x]:\n    end",
    "<!-- example -->\n{X}",
    "<div>\n{X}",
    "> :::note\n> {X}\n> :::\n> After",
    ":::note\n1. {X}\n2. next\n:::\nNext\n:::\nLast",
    ":::note \t\n{X}\n:::\t\n| Foo | Bar |\n|---|---|",
    "A plain paragraph\n\n{X}\n\n[B]: /docs",
  ];
  const inlineFrames = [
    "Try {T}.",
    "{T}?",
    "**{T}** / other",
    "_{T}_ / other",
    "Try [x]({T}) or {T}",
    "[{T}] or {T}\n\n[{T}]: /a",
    "Try [docs][{T}]. Before {T} or after.",
    "`{T}` then {T}.",
    "\\{T} then {T}.",
    'Try "{T}" and [b][ref].',
    "Try {T} or <suggestion><suggestion>inner</suggestion>.",
    "Try <code>{T}</code>, {T}.",
    "Try <![CDATA[{T}]]> and {T}.",
    "Try \\\\{T} .",
    "test\u00a0{T} then \u202f{T}",
    "Try *{T}* after ﹤svg﹥.",
    "Before <suggestion>use **and <suggestion>nested</suggestion>**.",
    "<!-- {T} --> {T}",
    'Try <a title="{T}">a</a> and {T}.',
    "Go [<suggestion>label](/url). Next {T}.",
    "[label]: <suggestion>\nUse {T}.",
    "Try <suggestion>do\ntext</suggestion>. Or {T}.",
    "$$ {T} $$",
    "Try <suggestion>T **bold** <x>bad</x></suggestion>. Or {T}.",
  ];

  for (const block of blockFrames) {
    for (const inline of inlineFrames) {
      for (const suffix of ["", "\n", "\n\n"]) {
        const input =
          block.replace("{X}", inline.replaceAll("{T}", chip)) + suffix;
        let prefix = "";
        try {
          const full = parser(SuggestionMarkedAstBuilder).append(input).ast;
          const base = parser(CydoMarkedAstBuilder).append(input).ast;
          if (JSON.stringify(full) !== JSON.stringify(base))
            throw new Error("Suggestion metadata changed the Markdown AST");

          const streaming = parser(SuggestionMarkedAstBuilder);
          for (const character of input) {
            prefix += character;
            const { ast } = streaming.append(character);
            for (const block of ast.children) suggestionsForBlock(block);
          }
        } catch (error) {
          throw new Error(
            `Markdown input ${JSON.stringify(input)} at prefix ${JSON.stringify(prefix)}`,
            { cause: error },
          );
        }
      }
    }
  }
});

it.each([
  ":::note <suggestion>=hello\nText <suggestion>inside</suggestion>.\n:::",
  ":::note\n[`<suggestion>`]: /docs\nTry <suggestion>read [`<suggestion>`]</suggestion>.\n:::",
  "[^<suggestion>word</suggestion>]: /note\n\nRead[^<suggestion>word</suggestion>]. Then <suggestion>do it</suggestion>.",
  "[^<suggestion>]: /note\n\nRead[^<suggestion>]. Then <suggestion>do it</suggestion>.",
])("preserves Markdown tokenization in %j", (source) => {
  const options = { gfm: true, breaks: true };
  expect(new SuggestionMarkedAstBuilder(options).parse(source)).toEqual(
    new CydoMarkedAstBuilder(options).parse(source),
  );
});
