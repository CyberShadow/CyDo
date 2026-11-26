import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { analyzePythonScript } from "./pythonFlow";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const fixtures = import.meta.glob<string>(
  "./fixtures/tree-sitter-python/*.txt",
  { eager: true, query: "?raw", import: "default" },
);

const cases = Object.entries(fixtures).flatMap(([path, fixture]) => {
  const sections = fixture.split(/^={4,}\n([^\n]+)\n(?::[^\n]*\n)*={4,}\n/gm);
  const cases = [];
  for (let index = 1; index < sections.length; index += 2) {
    const name = sections[index]!;
    const body = sections[index + 1]!;
    const separator = /^-{3,}$/m.exec(body);
    if (!separator)
      throw new Error(`Missing corpus separator in ${path}: ${name}`);
    cases.push({
      name: `${path.split("/").at(-1)} / ${name}`,
      script: body.slice(0, separator.index),
    });
  }
  return cases;
});

it.each(cases)("analyzes upstream corpus section $name", async ({ script }) => {
  await withTreeSitterTree("python", script, (root) => {
    expect(() => analyzePythonScript(root, script)).not.toThrow();
  });
});
