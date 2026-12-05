import { expect, it } from "vitest";
import {
  customHighlightLanguages,
  supportedHighlightLanguages,
} from "../highlightLanguages.mjs";
import {
  PROGRAM_COMMANDS,
  type CommandSpec,
  type SubcommandGroup,
} from "./shellProgramSpecs";

function* allSpecs(
  commands: Readonly<Record<string, CommandSpec | SubcommandGroup>>,
  prefix = "",
): Generator<[string, CommandSpec]> {
  for (const [command, spec] of Object.entries(commands)) {
    const name = prefix + command;
    if ("commands" in spec) {
      yield* allSpecs(spec.commands, name + " ");
    } else {
      yield [name, spec];
      if (spec.subcommands)
        yield* allSpecs(spec.subcommands.commands, name + " ");
    }
  }
}

it.each([...allSpecs(PROGRAM_COMMANDS)])(
  "%s has a valid program spec",
  (_name, spec) => {
    const names = spec.options.flatMap((option) => option.names);
    expect(new Set(names).size).toBe(names.length);
    for (const name of names) expect(name).toMatch(/^-/);
    for (const { arity } of spec.options) {
      if (arity.kind === "attached")
        expect(arity.pattern.source).toMatch(/^\^/);
    }
    expect([
      ...supportedHighlightLanguages,
      ...customHighlightLanguages,
    ]).toContain(spec.language);
    expect(
      spec.options.filter((option) => option.role?.kind === "operand-programs"),
    ).toHaveLength(spec.operandsWithoutSelector === undefined ? 0 : 1);
  },
);

it.each([
  ["python", "python3"],
  ["node", "nodejs"],
])("%s and %s share a command spec", (name, alias) => {
  expect(PROGRAM_COMMANDS[name]).toBeDefined();
  expect(PROGRAM_COMMANDS[name]).toBe(PROGRAM_COMMANDS[alias]);
});
