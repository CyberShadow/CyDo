import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { shellArgumentWords } from "./shellFdTable";
import { loadParsedShellDocument } from "./shellParser";
import { resolveProgramCommand } from "./shellProgramArgv";
import { configureTreeSitterAssets } from "./treeSitterRuntime";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

async function resolve(source: string) {
  const parsed = await loadParsedShellDocument(source);
  if (!parsed.ok) throw new Error(JSON.stringify({ source, parsed }));
  const { document } = parsed;
  expect(document.commands).toHaveLength(1);
  const command = document.commands[0]!;
  const redirects = command.redirectIds.map((id) => document.redirects[id]!);
  const argv = shellArgumentWords(command.arguments, redirects);
  return {
    argv,
    result: resolveProgramCommand(command, argv, document.source),
  };
}

const resolved: [source: string, programs: string[], stdin: boolean][] = [
  ["sqlite3 -- - 'select 71;'", ["select 71;"], false],
  ["psql - -c 'SELECT 71;'", ["SELECT 71;"], false],
  ["mysql - -e 'SELECT 71;'", ["SELECT 71;"], false],
  ["sqlite3 -cmd '' -cmd 'select 3;'", ["select 3;"], true],
  ["duckdb -cmd ''", [], true],
  ["psql -f file.sql -f -", [], true],
  ["psql -f - -f file.sql", [], true],
  ["duckdb -f one.sql -f two.sql", [], false],
  ["sqlite3 db 'a' 'b'", ["a", "b"], false],
  ['sqlite3 "$DB" x', ["x"], false],
  ["sqlite3 ~/x.db x", ["x"], false],
  ["sqlite3 t.db -readonly x -header", ["x"], false],
  ["sqlite3 t.db -- -1", ["-1"], false],
  ["sqlite3 -lookaside 1024 64 db x", ["x"], false],
  ["sqlite3 db --readonly -cmd '.headers on'", [".headers on"], true],
  ["psql -AX -c x --command y db user", ["x", "y"], false],
  ["psql -f - db", [], true],
  ["psql --file=- db", [], true],
  ["psql -f file db", [], false],
  ['psql -c "$q" db', [], false],
  ["mysql db -uroot -e x", ["x"], false],
  ["mariadb --protocol=socket -psecret -e x db", ["x"], false],
  ["mysql -p db", [], true],
  ["duckdb db -c x -list -s y", ["x", "y"], false],
  ["duckdb db x y", ["x", "y"], false],
  ["duckdb db x -c y", ["y", "x"], false],
  ["duckdb db x -f file", ["x"], false],
  ["duckdb db -cmd x", ["x"], true],
  ["jq -n - 42", ["-"], false],
  ["gh api - --jq .x", [".x"], false],
  ["jq -n -f -f file.jq", [], false],
  ["jq -r '.a' f", [".a"], false],
  ["jq -r ' .a ' \"$f\"", [" .a "], false],
  ["jq -n p.jq -f", [], false],
  ["jq -f p.jq -n", [], false],
  ["jq -nf p.jq", [], false],
  ["jq -f /dev/stdin", [], false],
  ["jq --args -r '.x' file", [".x"], false],
  ["jq -n -- -1", ["-1"], false],
  ["jq -L/tmp --arg n v --argjson j 3 '.x'", [".x"], false],
  ["gh api x --jq .y", [".y"], false],
  ["gh pr view 1 -q .y", [".y"], false],
  ["gh pr view --web=false 1 -w=false -q .y", [".y"], false],
  ["gh api x --input -q", [], false],
  ["R --vanilla --quiet - -e 'cat(71)'", ["cat(71)"], false],
  ["R --vanilla -", [], true],
  ["Rscript --vanilla - -e 'cat(71)'", [], true],
  ["perl - -e 'print 71;'", [], true],
  ["ruby - -e 'puts 71'", [], true],
  ["lua - -e 'print(71)'", [], true],
  ["php - -r 'echo 71;'", [], false],
  ["node - -e 'console.log(71)'", [], true],
  ["python3 - -c 'print(71)'", [], true],
  ["env POSIXLY_CORRECT=1 python3 -c x", ["x"], false],
  ["python3 -m this -m other", [], false],
  ["bash -cl 'echo x'", ["echo x"], false],
  ["python3 -c 'print(1)' arg", ["print(1)"], false],
  ["python3 -c 'print(1)' -c 'print(2)'", ["print(1)"], false],
  ["python3 -Ic 'print(1)'", ["print(1)"], false],
  ["python3 -Wignore -c 'print(1)'", ["print(1)"], false],
  ["python3 -I -W ignore -c 'print(1)'", ["print(1)"], false],
  ['python3 -W "$warnings" -c x', ["x"], false],
  ["python3 -m example -c x", [], false],
  ["python3 -I -", [], true],
  ["python3 -I", [], true],
  ["python3 -u", [], true],
  ["python3 - a b", [], true],
  ['python3 "$script" -c x', [], false],
  ['python3 -c "$code"', [], false],
  ["env MODE=test /usr/bin/python -I >out -c x", ["x"], false],
  ["perl -e 'print 3;' -w", ["print 3;"], false],
  ["perl -pie 's/a/z/'", [], false],
  ["perl -e 'print 3;' -e 'print 4;'", ["print 3;", "print 4;"], false],
  ['perl -e "$code" -e x', ["x"], false],
  ["perl -M strict -e x", ["x"], false],
  ["perl -0777 -pe 's/a/z/' file", ["s/a/z/"], false],
  ["perl -lne print file", ["print"], false],
  ["perl -F: -lane 'print $F[0]' file", ["print $F[0]"], false],
  ["perl -i.bak -pe 's/a/z/' file", ["s/a/z/"], false],
  ["perl -0pi -e 's/a/z/' file", ["s/a/z/"], false],
  ["perl", [], true],
  ["perl -", [], true],
  ["lua -le=math -e 'print(e.pi)'", ["print(e.pi)"], false],
  ["lua - arg", [], true],
  ["lua -- - arg", [], false],
  ["php", [], true],
  ["php - arg", [], false],
  ["php -- - arg", [], true],
  ["php -n -- script.php", [], true],
  ["php -nr 'echo 1;'", ["echo 1;"], false],
  ["php -dfoo=1 -r 'echo 1;'", ["echo 1;"], false],
  ["Rscript -e ' 1'", [" 1"], false],
  ["node -p -e '1+2'", ["1+2"], false],
  ["node --print -e '1+2'", ["1+2"], false],
  ["node -p --no-warnings", [], true],
  ["node --print - arg", [], true],
  ["node -p", [], true],
  ["node -p '1+2'", ["1+2"], false],
  ["perl -l0123ne 'print uc'", ["print uc"], false],
  ["perl -00000ne 'print uc'", ["print uc"], false],
  ["node -e 'console.log(1)' a --version b", ["console.log(1)"], false],
  ["node script.js -e x", [], false],
  ["nodejs -pe '1 + 2'", ["1 + 2"], false],
  ["node -- -e x", [], false],
  ["node --input-type=module", [], true],
  ["node - x", [], true],
  ["ruby -e 'puts 1' -e 'puts 2'", ["puts 1", "puts 2"], false],
  ["lua -l math -e x", ["x"], false],
  ["php -d display_errors=1 -r 'echo 1;'", ["echo 1;"], false],
  ["R --vanilla -e x", ["x"], false],
  ["R -", [], true],
  ["Rscript -e x", ["x"], false],
  ["Rscript", [], false],
  ["bash", [], true],
  ["bash -", [], true],
  ["bash -l", [], false],
  ["bash script.sh", [], false],
  ["bash -lc 'echo hello'", ["echo hello"], false],
  ["bash -l -c 'echo hello'", ["echo hello"], false],
  ["bash -c -l 'echo hello'", ["echo hello"], false],
  ["bash -c -- 'echo hello'", ["echo hello"], false],
  ["bash -c -l", [], false],
  ["bash -c --", [], false],
  ["sh -c 'echo hello'", ["echo hello"], false],
  ["zsh -cl 'echo hello'", ["echo hello"], false],
];

it.each(resolved)("resolves %s", async (source, programs, stdin) => {
  const { argv, result } = await resolve(source);
  expect(result?.resolution).toMatchObject({ kind: "resolved", stdin });
  if (result?.resolution.kind !== "resolved")
    throw new Error(JSON.stringify(result));
  expect(
    result.resolution.programs.map(({ argumentIndex }) => {
      const word = argv[argumentIndex];
      if (word?.kind !== "literal")
        throw new Error(`Expected literal argv[${argumentIndex}]`);
      expect(word).toHaveProperty("projection");
      return word.value;
    }),
  ).toEqual(programs);
});

const rejected: [source: string, reason: string][] = [
  ["sqlite3 - 'select 71;' 'select 73;'", "unknown option"],
  ["sqlite3 - 'select 71;'", "unknown option"],
  ["sqlite3 db - 'select 73;'", "unknown option"],
  [
    "env POSIXLY_CORRECT=1 psql -tAX postgres user -c 'SELECT 71;'",
    "POSIXLY_CORRECT assignment",
  ],
  [
    "POSIXLY_CORRECT=1 psql -tAX postgres user -c 'SELECT 71;'",
    "POSIXLY_CORRECT assignment",
  ],
  ["POSIXLY_CORRECT= env A=1 psql db -c x", "POSIXLY_CORRECT assignment"],
  ["env POSIXLY_CORRECT= sqlite3 db x", "POSIXLY_CORRECT assignment"],
  ["env POSIXLY_CORRECT=1 duckdb db x", "POSIXLY_CORRECT assignment"],
  ["env POSIXLY_CORRECT=1 mysql db -e x", "POSIXLY_CORRECT assignment"],
  ["env POSIXLY_CORRECT=1 mariadb db -e x", "POSIXLY_CORRECT assignment"],
  ["psql -c ''", "empty program value"],
  ["psql -f '' -c 'SELECT 71'", "empty program file"],
  ["psql --file= -f -", "empty program file"],
  ["duckdb -f ' ' -s 'SELECT 71'", "empty program file"],
  ["duckdb -c ''", "empty program value"],
  ["duckdb -s ''", "empty program value"],
  ["sqlite3 db -cmd", "missing option value"],
  ["sqlite3 db -pagecache 10", "missing option value"],
  ["psql -f", "missing option value"],
  ["mysql --execute ''", "empty program value"],
  ["sqlite3 db -rh x", "unknown option"],
  ["sqlite3 db -c x", "unknown option"],
  ["psql a b c", "too many operands"],
  ["psql -cfoo", "attached program value"],
  ["mysql -e x -e y", "concatenates SQL"],
  ["duckdb db -- x", "unknown option"],
  ["duckdb -", "unknown option"],
  ["env POSIXLY_CORRECT=1 jq '.x'", "POSIXLY_CORRECT assignment"],
  ["env POSIXLY_CORRECT=1 gh api x --jq .x", "POSIXLY_CORRECT assignment"],
  ["gh api x -q ''", "empty program value"],
  ["gh api x --jq=", "empty program value"],
  ["gh api x --header", "missing option value"],
  ["jq -n --arg name", "missing option value"],
  ["jq -L", "missing option value"],
  ["jq --indent=3 '.x'", "unknown option"],
  ["jq --raw-out '.x'", "unknown option"],
  ["jq -h '.x'", "unknown option"],
  ["jq -V '.x'", "unknown option"],
  ["jq --build-configuration '.x'", "unknown option"],
  ["gh api x --help=false --jq .y", "unknown option"],
  ["gh api x --jq=.y", "attached program value"],
  ["gh api x -q .y --jq .z", "repeated program option"],
  ["gh pr comment --body -q", "unknown subcommand"],
  ["perl -S", "unknown option"],
  ["perl -S -", "unknown option"],
  ["perl -S -- -", "unknown option"],
  ["perl -nS -", "unknown option"],
  ["ruby -S", "unknown option"],
  ["ruby -S -", "unknown option"],
  ["ruby -S -- -", "unknown option"],
  ["perl -e ''", "empty program value"],
  ["perl -E ''", "empty program value"],
  ["ruby -e ''", "empty program value"],
  ["lua -e '' -e x", "empty program value"],
  ["python3 -c '' -c x", "empty program value"],
  ["node -e ''", "empty program value"],
  ["node --eval ''", "empty program value"],
  ["node -p ''", "empty program value"],
  ["node --print ''", "empty program value"],
  ["node -pe ''", "empty program value"],
  ["php -r ''", "empty program value"],
  ["R --vanilla -- -e x", "unknown option"],
  ["Rscript -- -e x", "unknown option"],
  ["python3 -m", "missing option value"],
  ["python3 -m '' -c x", "empty program file"],
  ["python3 '-m '", "empty program file"],
  ["perl -I", "missing option value"],
  ["lua -l", "missing option value"],
  ["Rscript -e", "missing option value"],
  ["bash -lcl 'echo x'", "unknown option"],
  ["sh -cc 'echo x'", "unknown option"],
  ["zsh -ll -c 'echo x'", "unknown option"],
  ["bash -l -lc 'echo x'", "unsupported program option sequence"],
  ["bash -c -c 'echo x'", "unsupported program option sequence"],
  ["bash -lc -- 'echo x'", "unsupported program option sequence"],
  ["lua -e -v", "missing option value"],
  ["lua -l -", "missing option value"],
  ["lua -e'print(1)'", "attached program value"],
  ["php -rn 'echo 1;'", "attached program value"],
  ["R --vanilla -e --version", "invalid option value"],
  ["Rscript -e -1", "invalid option value"],
  ["Rscript -e ''", "invalid option value"],
  ["Rscript -e ' --version'", "invalid option value"],
  ["node -e --version", "missing option value"],
  ["node --eval -1", "missing option value"],
  ["node -pe --version", "missing option value"],
  ["node -r --version", "missing option value"],
  ["node --require -", "missing option value"],
  ["node --import -e '1+2'", "missing option value"],
  ["node --input-type --version", "missing option value"],
  ["node -p 1 -e 2", "repeated program option"],
  ["node --eval 1 --print 2", "repeated program option"],
  ["perl -0x41ne 'print uc'", "unknown option"],
  ["perl -l0x41ne 'print uc'", "unknown option"],
  ["perl -l1234ne 'print uc'", "unknown option"],
  ["python3 --bogus -c x", "unknown option"],
  ["node --eva x", "unknown option"],
  ["python3 -c", "missing option value"],
  ["node -e 1 --eval 2", "repeated program option"],
  ["node --eval='1 + 2'", "attached program value"],
  ["perl -e'print 1;' -e x", "attached program value"],
  ["python3 '-cprint(1)'", "attached program value"],
  ["bash -c 'echo hello' arg", "too many operands"],
  ...["bash", "sh", "zsh"].map((shell): [string, string] => [
    `${shell} "$opts" -c x`,
    "non-literal word at option-capable position",
  ]),
];

it.each(rejected)("rejects %s", async (source, reason) => {
  const { result } = await resolve(source);
  expect(result?.resolution.kind).toBe("rejected");
  if (result?.resolution.kind !== "rejected")
    throw new Error(JSON.stringify(result));
  expect(result.resolution.reason).toContain(reason);
});

it.each(["go run -e x", 'env MODE="$mode" python3 -c x'])(
  "does not recognize %s",
  async (source) => {
    expect((await resolve(source)).result).toBeNull();
  },
);
