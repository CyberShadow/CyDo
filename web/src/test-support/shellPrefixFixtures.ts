import { createHash } from "node:crypto";
import { afterAll, afterEach, expect } from "vitest";
import {
  buildFlowSourceTree,
  clipFlowSources,
  type FlowDocument,
  type FlowSource,
  type ProcessOutput,
  type ProgramSink,
} from "../lib/contentFlow";
import {
  analyzeEmbedded,
  childProgram,
  toolProgram,
  type EmbeddedMode,
} from "../lib/embeddedFlow";
import { loadParsedShellDocument } from "../lib/shellParser";
import { shellFlowDocument } from "../lib/shellSourceTree";
import { shellTailRepair } from "../lib/shellTailRepair";
import { prepareEmbedProjection } from "../lib/sourceTree";
import { buildSourceRenderPieces } from "../lib/sourceTreeRenderPlan";
import baseline from "./fixtures/shellPrefixBaseline.json";

// Each source hash maps to the digest of its ordered final prefix results
// before changes to streaming analysis. The initial entries were captured
// at 65682ccc1 and the nested-streaming additions at 71b3d6dfd. The
// 17-line stacked assignment entry was also captured at 65682ccc1.

export function expectSourceBounds(flow: FlowDocument, prefix: string) {
  for (const { span, value, child } of flow.sources) {
    expect(span.start, JSON.stringify(prefix)).toBeGreaterThanOrEqual(0);
    expect(span.end, JSON.stringify(prefix)).toBeGreaterThanOrEqual(span.start);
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

async function loadRepair(text: string, output: ProcessOutput) {
  const original = await loadParsedShellDocument(text);
  if (original.ok || !("completePrefix" in original)) return null;
  const repair = shellTailRepair(text);
  if (repair === null) return null;
  const candidate = text.slice(0, repair.cut) + repair.closer;
  const parsed = await loadParsedShellDocument(candidate);
  if (!parsed.ok) return null;

  const closedSources = new Set<FlowSource>();
  const decoded = shellFlowDocument(
    parsed.document,
    output,
    text,
    (source, syntaxEnd) => {
      if (syntaxEnd <= repair.cut) closedSources.add(source);
    },
  );
  return {
    cut: repair.cut,
    candidate,
    decoded,
    closedSources,
    clipped: clipFlowSources(decoded, repair.cut, text),
  };
}

function expectAuthoredPayloads(
  flow: FlowDocument,
  {
    cut,
    candidate,
    decoded,
  }: NonNullable<Awaited<ReturnType<typeof loadRepair>>>,
) {
  const prefix = flow.text;
  for (const source of flow.sources) {
    const { span, value } = source;
    expect(span.end, JSON.stringify(prefix)).toBeLessThanOrEqual(cut);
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

async function expectStreamingProjection(
  flow: FlowDocument,
  program: ProgramSink,
  mode: EmbeddedMode,
  prefix: string,
) {
  const repair =
    flow.language === "bash" && mode === "streaming"
      ? await loadRepair(flow.text, program.output)
      : null;
  if (repair) expectAuthoredPayloads(flow, repair);
  expect(
    buildSourceRenderPieces(buildFlowSourceTree(flow))
      .map((piece) => (piece.kind === "rich" ? piece.sourceText : piece.text))
      .join(""),
    JSON.stringify(prefix),
  ).toBe(flow.text);
  // Attaching children preserves source order. The repaired shell identifies
  // which parent sources closed in authored text, independent of flow caching.
  if (repair) {
    expect(
      flow.sources.map(({ span }) => span),
      JSON.stringify(prefix),
    ).toEqual(repair.clipped.sources.map(({ span }) => span));
  }
  for (const [index, source] of flow.sources.entries()) {
    const { child } = source;
    if (child) {
      const childMode =
        child.language === "bash" &&
        repair &&
        !repair.closedSources.has(repair.clipped.sources[index]!)
          ? "streaming"
          : "final";
      await expectStreamingProjection(
        child,
        childProgram(source),
        childMode,
        prefix,
      );
    }
  }
}

function canonical(_key: string, value: unknown): unknown {
  return value && typeof value === "object" && !Array.isArray(value)
    ? Object.fromEntries(
        Object.entries(value).sort(([a], [b]) => a.localeCompare(b)),
      )
    : value;
}

async function expectPrefixDigest(
  source: string,
  digests: Readonly<Record<string, string>>,
) {
  const program = toolProgram("bash");
  const digest = createHash("sha256");
  for (let end = 0; end <= source.length; end++) {
    const prefix = source.slice(0, end);
    const flow = await analyzeEmbedded(program, prefix, "streaming");
    const final = await analyzeEmbedded(program, prefix, "final");
    if (flow !== null) {
      expect(flow.text, JSON.stringify(prefix)).toBe(prefix);
      expectSourceBounds(flow, prefix);
      await expectStreamingProjection(flow, program, "streaming", prefix);
    }
    digest.update(JSON.stringify(final, canonical) + "\n");
  }
  const key = createHash("sha256").update(source).digest("hex");
  expect(digest.digest("hex"), JSON.stringify(source)).toBe(digests[key]);
}

// Each test sweeps its own captured sources, which bound its hook's work.
export function captureShellFixtures(suite: keyof typeof baseline) {
  const digests: Readonly<Record<string, string>> = baseline[suite];
  const captured = new Set<string>();
  const pending = new Set<string>();
  afterEach(async () => {
    const sources = [...pending];
    pending.clear();
    for (const source of sources) {
      await expectPrefixDigest(source, digests);
      captured.add(source);
    }
  });
  afterAll(() => {
    expect([...pending]).toEqual([]);
  });
  return (source: string) => {
    if (captured.has(source) || pending.has(source)) return;
    pending.add(source);
  };
}
