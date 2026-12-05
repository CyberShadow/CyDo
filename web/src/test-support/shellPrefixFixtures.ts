import { createHash } from "node:crypto";
import { afterAll, expect } from "vitest";
import {
  buildFlowSourceTree,
  toolOutput,
  type FlowDocument,
  type FlowSource,
} from "../lib/contentFlow";
import {
  analyzeEmbedded,
  isFinalBashFlow,
  toolProgram,
} from "../lib/embeddedFlow";
import { loadParsedShellDocument } from "../lib/shellParser";
import { shellFlowDocument } from "../lib/shellSourceTree";
import { shellTailRepair } from "../lib/shellTailRepair";
import { prepareEmbedProjection } from "../lib/sourceTree";
import { buildSourceRenderPieces } from "../lib/sourceTreeRenderPlan";
import baseline from "./fixtures/shellPrefixBaseline.json";

// Each source hash maps to the digest of its ordered final prefix results
// from the unchanged analyzer at 65682ccc1.

function expectSourceBounds(flow: FlowDocument, prefix: string) {
  for (const { span, value, child } of flow.sources) {
    expect(span.end, JSON.stringify(prefix)).toBeLessThanOrEqual(
      flow.text.length,
    );
    if (child) {
      expect(child.text, JSON.stringify(prefix)).toBe(value.text);
      expectSourceBounds(child, prefix);
    }
  }
}

function projectFlowSource(source: FlowSource) {
  return prepareEmbedProjection({
    kind: "embed",
    span: source.span,
    projection: source.value.projection,
    content: { language: "text", text: source.value.text, segments: [] },
  })?.();
}

async function expectAuthoredPayloads(flow: FlowDocument, prefix: string) {
  if (flow.sources.length === 0 || isFinalBashFlow(flow)) return;
  const repair = shellTailRepair(prefix)!;
  const candidate = prefix.slice(0, repair.cut) + repair.closer;
  const parsed = await loadParsedShellDocument(candidate);
  expect(parsed.ok, JSON.stringify(prefix)).toBe(true);
  if (!parsed.ok) throw new Error("Expected the repair candidate to parse");
  const decoded = shellFlowDocument(parsed.document, toolOutput);
  for (const source of flow.sources) {
    const { span, value } = source;
    expect(span.end, JSON.stringify(prefix)).toBeLessThanOrEqual(repair.cut);
    const authored = prefix.slice(span.start, span.end);
    expect(candidate.slice(span.start, span.end)).toBe(authored);
    expect(projectFlowSource(source)?.(value.text.length)).toBe(span.end);
    if (source.origin.construct === "heredoc-body") {
      expect(value.text, JSON.stringify(prefix)).toBe(authored);
    }

    // The parser decodes escapes and quoted joins. Compare that decoded prefix
    // only when its projection ends on the same boundary in the authored text.
    const reference = decoded.sources.find(
      (original) =>
        original.span.start === span.start &&
        original.origin.construct === source.origin.construct &&
        projectFlowSource(original)?.(value.text.length) === span.end,
    );
    expect(value.text, JSON.stringify(prefix)).toBe(
      reference?.value.text.slice(0, value.text.length),
    );
  }
}

function canonical(_key: string, value: unknown): unknown {
  return value && typeof value === "object" && !Array.isArray(value)
    ? Object.fromEntries(
        Object.entries(value).sort(([a], [b]) => a.localeCompare(b)),
      )
    : value;
}

export function captureShellFixtures(suite: keyof typeof baseline) {
  const sources = new Set<string>();
  afterAll(async () => {
    const program = toolProgram("bash");
    const digests: Readonly<Record<string, string>> = baseline[suite];
    for (const source of sources) {
      const digest = createHash("sha256");
      for (let end = 0; end <= source.length; end++) {
        const prefix = source.slice(0, end);
        const flow = await analyzeEmbedded(program, prefix, "streaming");
        if (flow !== null) {
          expect(flow.text, JSON.stringify(prefix)).toBe(prefix);
          expectSourceBounds(flow, prefix);
          await expectAuthoredPayloads(flow, prefix);
          expect(
            buildSourceRenderPieces(buildFlowSourceTree(flow))
              .map((piece) =>
                piece.kind === "rich" ? piece.sourceText : piece.text,
              )
              .join(""),
            JSON.stringify(prefix),
          ).toBe(prefix);
        }
        const final = await analyzeEmbedded(program, prefix, "final");
        digest.update(JSON.stringify(final, canonical) + "\n");
      }
      const key = createHash("sha256").update(source).digest("hex");
      expect(digest.digest("hex"), JSON.stringify(source)).toBe(digests[key]);
    }
  }, 120_000);
  return (source: string) => {
    sources.add(source);
  };
}
