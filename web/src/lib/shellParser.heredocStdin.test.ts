import { toolOutput } from "./contentFlow";
import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { loadParsedShellDocument } from "./shellParser";
import { buildFlowSourceTree } from "./contentFlow";
import { shellFlowDocument } from "./shellSourceTree";
import { configureTreeSitterAssets } from "./treeSitterRuntime";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

it.each([
  { label: "a single-quoted dash", dash: "'-'", syntax: "raw_string" },
  { label: "a double-quoted dash", dash: '"-"', syntax: "string" },
  { label: "a bare dash", dash: "-", syntax: "synthetic" },
])("builds a rich Python heredoc with $label", async ({ dash, syntax }) => {
  const parsed = await loadParsedShellDocument(
    `python3 ${dash} <<'PY'\npass\nPY`,
  );
  expect(parsed.ok).toBe(true);
  if (!parsed.ok) return;

  const { document } = parsed;
  const args = document.commands[0]!.arguments;
  expect(args).toMatchObject([
    {
      synthetic: syntax === "synthetic",
      word: { kind: "literal", syntax, value: "-" },
    },
  ]);

  const tree = buildFlowSourceTree(shellFlowDocument(document, toolOutput));

  const body = tree.segments.find(
    (segment) =>
      segment.kind === "embed" && segment.origin?.construct === "heredoc-body",
  );
  expect(body).toMatchObject({
    presentation: { kind: "rich" },
    content: { language: "python", text: "pass" },
  });
});
