import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { analyzeEmbedded, toolProgram } from "./embeddedFlow";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { shellTailRepair } from "./shellTailRepair";

it.each([
  [String.raw`echo "a\"b`, '"'],
  [`"$(echo 'x`, `')"`],
  ["echo $((1 + 2)", ")"],
  ["echo $((1 + (2", ")))"],
  ["echo $((1 + (2)", "))"],
  ["echo $((1 + (2))", ")"],
  ["echo ${x:-fallback", "}"],
  [String.raw`echo $'a\'b`, "'"],
  ["echo `date", "`"],
  ["(echo x", ")"],
  ["cat <<'EOF'\nit's", "\nEOF"],
  ["cat <<'EOF'\nit's\n", "EOF"],
  ["cat <<EOF\n$(", "\nEOF"],
  ["cat <<EOF\n$(\n", "EOF"],
  ["cat <<EOF\nbody\nEO", "\nEOF"],
  ["echo $(cat <<EOF\nbody", "\nEOF\n)"],
  ["echo $(cat <<EOF\nbody\nEOF", "\n)"],
  ["echo $(cat <<EOF\r\nbody\r\nEOF\r", "\n)"],
  ["echo $(cat <<EOF\r\nbody\r\nEOF\r\n", ")"],
  ["echo $(cat <<EOF\nbody\nEOF\n", ")"],
  ['echo "$(cat <<EOF\nbody\nEOF', '\n)"'],
  ["cat <<A <<B\nfirst", "\nA\nB"],
  ["cat <<A <<B\nfirst\nA\nsecond", "\nB"],
  ["cat <<-EOF\n\tbody", "\nEOF"],
])("closes the open contexts in %j", (text, closer) => {
  expect(shellTailRepair(text)).toEqual({ cut: text.length, closer });
});

it.each(["# don't", "echo x#y", "echo 'complete'", "cat <<-EOF\n\tx\n\tEOF"])(
  "leaves complete input %j alone",
  (text) => {
    expect(shellTailRepair(text)).toBeNull();
  },
);

it.each(["|", "|&", "&&", "||", "2>", "<<", "\\\n"])(
  "cuts a dangling %j and its trailing blanks",
  (tail) => {
    const prefix = "echo x ";
    expect(shellTailRepair(prefix + tail + " \t")).toEqual({
      cut: prefix.length,
      closer: "",
    });
  },
);

it.each(["|", "|&", "&&", "||", "2>", "<<"])(
  "composes the cut of %s with a trailing escape",
  (operator) => {
    const prefix = "echo x ";
    for (const escape of ["\\", "\\\n", "\\\n\\", "\\\r\n\\"]) {
      expect(shellTailRepair(prefix + operator + " " + escape)).toEqual({
        cut: prefix.length,
        closer: "",
      });
    }
  },
);

it("keeps an escaped space and trailing blanks", () => {
  expect(shellTailRepair("echo x \\ \t")).toBeNull();
});

it("keeps the first dangling operator before a trailing escape", () => {
  const prefix = "echo x | ";
  for (const escape of ["\\", "\\\n", "\\\n\\", "\\\r\n\\"]) {
    expect(shellTailRepair(prefix + "2> " + escape)).toEqual({
      cut: prefix.length,
      closer: "",
    });
  }
});

it.each([
  ["shell blanks preserve a cut", "echo x | \t\n", "echo x ", ""],
  ["an ordinary word cancels a cut", "echo x | y", "echo x | y", ""],
  ["an escaped word cancels a cut", "echo x | \\#", "echo x | \\#", ""],
  ["a shell separator cancels a cut", "echo x | ;", "echo x | ;", ""],
  ["a word-internal hash is opaque", "echo x | y#z", "echo x | y#z", ""],
  ["a comment cancels a cut", "echo x | # comment", "echo x | # comment", ""],
  ["even an empty comment cancels a cut", "echo x | #", "echo x | #", ""],
  ["a comment ends at LF", "echo x # comment\ny |", "echo x # comment\ny ", ""],
  [
    "an open comment precedes the outer closer",
    "$(echo x # )",
    "$(echo x # )",
    "\n)",
  ],
  [
    "a closed single quote resumes shell operators",
    "echo '#' |",
    "echo '#' ",
    "",
  ],
  [
    "a closed double quote resumes shell operators",
    'echo "#" |',
    'echo "#" ',
    "",
  ],
  [
    "a closed ANSI quote resumes shell operators",
    "echo $'#' |",
    "echo $'#' ",
    "",
  ],
  [
    "a closed parameter resumes shell operators",
    "echo ${x} |",
    "echo ${x} ",
    "",
  ],
  [
    "closed arithmetic resumes shell operators",
    "echo $((1)) |",
    "echo $((1)) ",
    "",
  ],
  [
    "a closed command substitution resumes shell operators",
    "echo $(x) |",
    "echo $(x) ",
    "",
  ],
  ["closed backticks resume shell operators", "echo `x` |", "echo `x` ", ""],
  ["a closed subshell resumes shell operators", "(x) |", "(x) ", ""],
  ["single quotes consume backslashes literally", "echo '\\", "echo '\\", "'"],
  [
    "ANSI quotes consume shell syntax literally",
    "echo $'$(#",
    "echo $'$(#",
    "'",
  ],
  ["double quotes keep an apostrophe literal", "echo \"a'", "echo \"a'", '"'],
  [
    "parameter mode consumes shell punctuation",
    "echo ${x:-#|",
    "echo ${x:-#|",
    "}",
  ],
  [
    "arithmetic mode consumes shell punctuation",
    "echo $((1 | 2",
    "echo $((1 | 2",
    "))",
  ],
  ["a closer cancels a dangling inner cut", "echo $(x |)", "echo $(x |)", ""],
  ["an ordinary redirect has no fd", "echo x >", "echo x ", ""],
  ["an fd is part of the dangling token", "echo x 2>", "echo x ", ""],
  ["digits in a word are not an fd", "echo x2>", "echo x2", ""],
  [
    "a pending header cannot cross a context closer",
    "echo $(cat <<EOF)",
    "echo $(cat <<EOF)",
    "",
  ],
  [
    "a pending unquoted delimiter is used as typed",
    "cat <<EO",
    "cat <<EO",
    "\nEO",
  ],
  [
    "a partial single-quoted delimiter is queued",
    "cat <<'EO",
    "cat <<'EO",
    "'\nEO",
  ],
  [
    "a partial double-quoted delimiter is queued",
    'cat <<"EO',
    'cat <<"EO',
    '"\nEO',
  ],
  [
    "a partial delimiter gets nested closers in order",
    `echo "$(cat <<'EOF`,
    `echo "$(cat <<'EOF`,
    `'\nEOF\n)"`,
  ],
  [
    "a partial quote cannot use a later LF as EOF",
    "cat <<'EO\n",
    "cat <<'EO\n",
    "'",
  ],
  [
    "a blank body allows the dangling operator cut",
    "cat <<EOF |\n \n",
    "cat <<EOF ",
    "\nEOF",
  ],
  [
    "an authored body invalidates the cut",
    "cat <<EOF |\nconst x = 1;",
    "cat <<EOF |\nconst x = 1;",
    "\nEOF",
  ],
  [
    "a body comment is authored data",
    "cat <<EOF |\n# data",
    "cat <<EOF |\n# data",
    "\nEOF",
  ],
  [
    "a terminator invalidates the cut",
    "cat <<EOF |\nEOF",
    "cat <<EOF |\nEOF",
    "",
  ],
  [
    "a closed body returns to shell mode",
    "cat <<EOF\nx\nEOF\ny |",
    "cat <<EOF\nx\nEOF\ny ",
    "",
  ],
])("%s", (_transition, text, kept, closer) => {
  expect(shellTailRepair(text)).toEqual(
    kept === text && closer === "" ? null : { cut: kept.length, closer },
  );
});

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

it.each([
  "cat > partial.ts <<E",
  "cat > partial.ts <<'E",
  'cat > partial.ts <<"E',
  `echo "$(cat <<'E`,
])("builds a tree as the heredoc delimiter arrives in %j", async (start) => {
  const quote = start.includes("'") ? "'" : start.endsWith('"E') ? '"' : "";
  const command = start + "OF" + quote;
  for (let end = start.length; end <= command.length; end++) {
    const prefix = command.slice(0, end);
    const flow = await analyzeEmbedded(
      toolProgram("bash"),
      prefix,
      "streaming",
    );
    expect(flow?.text, JSON.stringify(prefix)).toBe(prefix);
  }
});

it.each([
  "echo x | # comment",
  "cat > f.ts <<EOF |\nconst x = 1;",
  "cat > f.ts <<EOF |\nconst x = 1;\nEOF",
])(
  "uses final fallback when a dangling operator precedes authored text in %j",
  async (source) => {
    const program = toolProgram("bash");
    const final = await analyzeEmbedded(program, source, "final");
    expect(await analyzeEmbedded(program, source, "streaming")).toBe(final);
  },
);

const cutCases: readonly [
  input: string,
  cut: number | null,
  closer: string,
  result: "repair" | "fallback" | "final",
][] = [
  ["echo x | \\", 7, "", "repair"],
  ["echo x | \\\n", 7, "", "repair"],
  ["echo x | # comment", null, "", "fallback"],
  ["echo x | #", null, "", "fallback"],
  ["cat > f.ts <<EOF |\nconst x = 1;", 31, "\nEOF", "fallback"],
  ["cat > f.ts <<EOF |\nconst x = 1;\nEOF", null, "", "fallback"],
  ["echo x | |", 9, "", "fallback"],
  ["echo x >>>", 9, "", "fallback"],
  ["echo x | 2>", 9, "", "fallback"],
  ["echo x && ||", 10, "", "fallback"],
  ["echo x | <<", 9, "", "fallback"],
  ["echo $(x | |", 11, ")", "fallback"],
  ["echo x | \\\n|", 11, "", "fallback"],
  ["echo x | 2> \\", 9, "", "fallback"],
  ["echo x 2>&", 7, "", "repair"],
  ["echo x 2>&1", null, "", "final"],
  ["echo x <<", 7, "", "repair"],
  ["echo x <<<", 7, "", "repair"],
  ["echo x &>", 7, "", "repair"],
  ["echo x >|", 7, "", "repair"],
  ["echo x2>", 7, "", "repair"],
  ["echo $(x |", 9, ")", "repair"],
  ["echo `x |", 8, "`", "repair"],
  ["(x |", 3, ")", "repair"],
  ["echo $(x |)", null, "", "fallback"],
  ["echo $(cat <<EOF |", 17, "\nEOF\n)", "repair"],
  ["echo $(cat <<EOF |\nbody", 23, "\nEOF\n)", "fallback"],
  ["echo x | \\\n \\\n", 7, "", "repair"],
  ["echo x | \\\n \\\r\n", 7, "", "repair"],
  ["echo x \\\n", 7, "", "repair"],
  ["echo x \\\n|", 7, "", "repair"],
  ["echo x 2>> \\\n", 7, "", "repair"],
  ["echo x |\r\n", 7, "", "repair"],
  ["echo x \\\r", null, "", "fallback"],
  ["echo x \\ ", null, "", "fallback"],
  ["echo x | \\|", null, "", "final"],
  ['echo "a\\', 7, '"', "repair"],
  ["echo $'a\\", 8, "'", "repair"],
  ["cat <<EOF |", 10, "\nEOF", "repair"],
  ["cat <<EOF |\n", 10, "\nEOF", "repair"],
  ["cat <<EOF |\n \n", 10, "\nEOF", "repair"],
  ["cat <<EOF \\\n", 10, "\nEOF", "repair"],
  ["echo x # |\n", null, "", "final"],
  ["echo x\n|", 7, "", "repair"],
  ["echo x ; |", 9, "", "repair"],
  ["(( x >", 6, "))", "fallback"],
  ["(( x |", 6, "))", "fallback"],
  ["if(( x |", 8, "))", "fallback"],
  ["(( x ))# comment |", null, "", "final"],
  ["(echo hi)# comment |", null, "", "final"],
  ["echo $(x)#word |", 15, "", "repair"],
];

it.each([
  ["echo $'a\\\nPAYLOAD", "'"],
  ["echo $'a\\\r\nPAYLOAD", "'"],
  ["case x in x)# comment |", ""],
])("preserves authored content in %j", (input, closer) => {
  expect(shellTailRepair(input)).toEqual(
    closer === "" ? null : { cut: input.length, closer },
  );
});

it.each([
  ["echo <(true)#word |", 18],
  ["echo >(true)#word |", 18],
  ["echo 2>(true)#word |", 19],
  ["x=(foo)#word |", 13],
])(
  "keeps the shell word open after the closing parenthesis in %j",
  (input, cut) => {
    expect(shellTailRepair(input)).toEqual({ cut, closer: "" });
  },
);

it.each([
  ["echo ${verify:-abc", "}"],
  ["echo $((1", "))"],
])(
  "drops a still-typing backslash or line continuation in %j",
  (prefix, closer) => {
    for (const escape of ["\\", "\\\n", "\\\r\n"]) {
      expect(shellTailRepair(prefix + escape)).toEqual({
        cut: prefix.length,
        closer,
      });
    }
  },
);

it.each(cutCases)("classifies the cut suffix of %j", (input, cut, closer) => {
  expect(shellTailRepair(input)).toEqual(cut === null ? null : { cut, closer });
});

it.each(cutCases)(
  "uses the expected parse for %j",
  async (input, _cut, _closer, result) => {
    const program = toolProgram("bash");
    const streaming = await analyzeEmbedded(program, input, "streaming");
    const final = await analyzeEmbedded(program, input, "final");
    if (result === "repair") {
      expect(streaming?.text).toBe(input);
      expect(streaming).not.toBe(final);
    } else {
      expect(streaming).toBe(final);
      if (result === "final") expect(final?.text).toBe(input);
    }
  },
);
