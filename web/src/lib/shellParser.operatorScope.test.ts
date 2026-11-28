import { beforeAll, expect, it } from "vitest";
import {
  loadParsedShellDocument,
  type ParsedShellDocument,
} from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const bash = (id: number) => `bash -c 'echo ${id}'`;
const python = "bash -c 'python3 - <<PY\nprint(7)\nPY'";
const quote = (source: string) => "'" + source.replaceAll("'", "'\"'\"'") + "'";
const heredocBody = "\ntext || true |& cat; false &\nEOF";

function documentMarkers(document: ParsedShellDocument, before: number) {
  return document.embeddedInvocations
    .filter(
      (invocation) =>
        document.commands[invocation.commandId]!.span.start < before,
    )
    .flatMap(({ payload }) => {
      const match = payload.text.match(/^echo (\d+)$|\bprint\((\d+)\)/);
      return match ? [Number(match[1] ?? match[2])] : [];
    });
}

async function markers(source: string, before = Number.POSITIVE_INFINITY) {
  const parsed = await loadParsedShellDocument(source);
  if (!parsed.ok) throw new Error(JSON.stringify({ source, parsed }));
  return documentMarkers(parsed.document, before);
}

type Pair = [prefix: string, tail: string, retained: number[]];
const cases: Pair[] = [
  [`${bash(1)} | ${bash(2)} | cat`, " || true", []],
  [`${bash(1)} && cat >x`, " |& true", [1]],
  [`${bash(1)} >/tmp/one && ${bash(2)} >/tmp/two |& cat`, " && true", [1]],
  [`${python} | cat`, " |& true && true", []],
  [`${python} | cat`, " | true || true && true", []],
  [`${bash(1)} && ${bash(2)} || ${bash(3)} && ${bash(4)} | cat`, "", [4]],
  [`${bash(1)} && cat`, ` || ${bash(3)} && ${bash(4)}`, []],
  [`${bash(1)} | cat`, " | true", [1]],
  [`${bash(1)} && cat`, " && true", [1]],
  [`${bash(1)}; cat`, " || true", [1]],
  [`${bash(1)}\ncat`, " || true", [1]],
  [`${bash(1)} & cat`, " && true", []],
  [`${bash(1)} && ${bash(2)} & ${bash(3)} | cat`, " && true", [3]],
  [`${bash(1)} && cat`, " || true |& cat", []],
  [`${bash(1)} | cat`, " && true |& cat", [1]],
  [`${bash(1)} | cat`, " | cat |& true >out", []],
  [`${bash(1)} | cat`, " | cat || true >out", []],
  [`${bash(1)} && cat`, " | cat |& true >out && true", [1]],
  [`${bash(1)} | cat`, " | cat >o || true", []],
  [`${bash(1)} && cat`, " | cat >o && true |& cat", [1]],
  [`${bash(1)} | cat`, " | cat >o | cat && true |& cat", [1]],
  [`${bash(1)} | cat`, " | echo '|| |& ; &'", [1]],
  [`${bash(1)} | cat`, " | true # || true", [1]],
  [`${bash(1)} | cat`, " | echo $(false || true)", [1]],
  [`${bash(1)} | cat`, " | (false || true)", [1]],
  [`${bash(1)} | cat`, " && { echo x |& cat; }", [1]],
  [`${bash(1)} | (false || true) | cat`, "", [1]],
  [`${bash(1)} | { echo x |& cat; } | cat`, "", [1]],
  [`${bash(1)} | echo '|| |& ; &' | cat`, "", [1]],
  [`${bash(1)} | echo $(false || true) | cat`, "", [1]],
  [`${bash(1)} | echo x | # || false\ncat`, "", [1]],
];

for (const stages of [2, 3, 4]) {
  for (let boundary = 1; boundary < stages; boundary++) {
    for (const operator of ["||", "|&"]) {
      for (let redirected = 0; redirected < stages; redirected++) {
        const commands = Array.from(
          { length: stages },
          (_, i) =>
            (i < boundary ? bash(i + 2) : "cat") +
            (i === redirected ? " >file" : ""),
        );
        cases.push([
          bash(1) + " && " + commands.slice(0, boundary).join(" | "),
          " " +
            operator +
            " " +
            commands.slice(boundary).join(" | ") +
            " && true",
          operator === "|&" ? [1] : [],
        ]);
      }
    }
  }
}

it.each(cases)(
  "agrees on invocation scope for %s <header>%s",
  async (prefix, tail, retained) => {
    expect(await markers(prefix + tail, prefix.length)).toEqual(retained);
    expect(
      await markers(prefix + " <<EOF" + tail + heredocBody, prefix.length),
    ).toEqual(retained);
  },
);

it("discovers only the pipeline after the final AND in an OR prefix", async () => {
  const source = `${bash(1)} && ${bash(2)} || ${bash(3)} && ${bash(4)}`;
  expect(await markers(source)).toEqual([4]);
});

it.each([
  [" && cat |& true", [7]],
  [" || cat | true", []],
] as const)(
  "handles a pipeline in the heredoc right field after %s",
  async (tail, retained) => {
    expect(await markers("python3 - <<PY" + tail + "\nprint(7)\nPY")).toEqual(
      retained,
    );
  },
);

it.each(["bash -c", "zsh -lc"])(
  "applies the same scope in a %s payload",
  async (wrapper) => {
    for (const [prefix, tail, retained] of cases) {
      for (const header of [false, true]) {
        const body = header
          ? prefix + " <<EOF" + tail + heredocBody
          : prefix + tail;
        const parsed = await loadParsedShellDocument(
          wrapper + " " + quote(body),
        );
        if (!parsed.ok) throw new Error(JSON.stringify(parsed));
        const child = parsed.document.embeddedInvocations[0]!.child;
        expect(child?.source).toBe(body);
        expect(documentMarkers(child!, prefix.length), body).toEqual(retained);
      }
    }
  },
);
