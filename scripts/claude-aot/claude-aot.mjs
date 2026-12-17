import { parseArgs } from "node:util";
import { behaviourCommand } from "./behaviour.mjs";
import { diffCommand } from "./diff.mjs";
import { layoutsCommand } from "./lib/image.mjs";
import { fetchCommand, infoCommand, stringsCommand } from "./lib/strings.mjs";

import { selfcheckCommand, traceCommand } from "./trace.mjs";

const commands = new Map([
  ["fetch", { usage: "<version>…", multiple: true, run: fetchCommand }],
  ["info", { usage: "<version|path>", run: infoCommand }],
  [
    "strings",
    {
      usage: "<version|path> [--grep RE]",
      options: { grep: { type: "string" } },
      run: stringsCommand,
    },
  ],
  [
    "layouts",
    {
      usage: "<version|path> --field NAME [--field NAME]…",
      options: { field: { type: "string", multiple: true } },
      required: "field",
      run: layoutsCommand,
    },
  ],
  [
    "diff",
    {
      usage:
        "<old> <new> [--focus F,…] [--no-sdk] [--out FILE] [--all-strings]",
      count: 2,
      options: {
        focus: { type: "string" },
        "no-sdk": { type: "boolean" },
        out: { type: "string" },
        "all-strings": { type: "boolean" },
      },
      run: diffCommand,
    },
  ],
  [
    "behaviour",
    {
      usage:
        "<old> <new> [--scenario S]… [--repeat N] [--no-netns] [--verbose|-v] [--out FILE]",
      count: 2,
      options: {
        scenario: { type: "string", multiple: true },
        repeat: { type: "string" },
        "no-netns": { type: "boolean" },
        verbose: { type: "boolean", short: "v" },
        out: { type: "string" },
      },
      run: behaviourCommand,
    },
  ],
  [
    "trace",
    {
      usage:
        "<version|path> <field> [--function N] [--full] [--window N] [--allocator ADDR] [--string-loader ADDR]",
      count: 2,
      options: {
        function: { type: "string" },
        full: { type: "boolean" },
        window: { type: "string" },
        allocator: { type: "string", multiple: true },
        "string-loader": { type: "string", multiple: true },
      },
      run: traceCommand,
    },
  ],
  ["selfcheck", { usage: "<version|path>", run: selfcheckCommand }],
]);

try {
  const [name, ...args] = process.argv.slice(2);
  const command = commands.get(name);
  if (!command) {
    const usage = [...commands]
      .map(([key, { usage }]) => `  ${key} ${usage}`)
      .join("\n");
    throw new Error(
      `Usage: node scripts/claude-aot/claude-aot.mjs <command> …\n${usage}`,
    );
  }
  const { positionals, values } = parseArgs({
    args,
    options: command.options,
    allowPositionals: true,
  });
  if (
    !positionals.length ||
    (!command.multiple && positionals.length !== (command.count ?? 1)) ||
    (command.required && !values[command.required])
  ) {
    throw new Error(`Usage: ${name} ${command.usage}`);
  }
  await command.run(positionals, values);
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
