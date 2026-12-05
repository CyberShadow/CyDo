import { langFromPath } from "../highlight";
import type {
  SourceEmbedOrigin,
  SourceNode,
  SourceProjection,
  SourceSegment,
  SourceSpan,
} from "./sourceTree";

export type FlowValue = Readonly<{
  text: string;
  projection: SourceProjection;
}>;

export type OutputBinding =
  | Readonly<{ kind: "file"; path: string; mode: "overwrite" | "append" }>
  | Readonly<{ kind: "discard" }>
  | Readonly<{ kind: "tool-output" }>
  | Readonly<{ kind: "unknown" }>;

export type ProcessOutput = Readonly<{
  stdout: OutputBinding;
  stderr: OutputBinding;
}>;

const toolOutputBinding = { kind: "tool-output" } as const;
const unknownBinding = { kind: "unknown" } as const;

export const toolOutput: ProcessOutput = {
  stdout: toolOutputBinding,
  stderr: toolOutputBinding,
};

export const unknownOutput: ProcessOutput = {
  stdout: unknownBinding,
  stderr: unknownBinding,
};

export type ProgramSink = Readonly<{
  kind: "program";
  language: string;
  channel: "stdin" | "argv";
  output: ProcessOutput;
}>;

export type StreamSink = OutputBinding | ProgramSink;

export type FlowSink =
  | StreamSink
  | Readonly<{ kind: "file-fragment"; path: string }>;

export type FlowSource = Readonly<{
  span: SourceSpan;
  layout: "block" | "inline";
  origin: SourceEmbedOrigin;
  value: FlowValue;
  sinks: readonly FlowSink[];
  child: FlowDocument | null;
}>;

export type FlowDocument = Readonly<{
  language: string;
  text: string;
  sources: readonly FlowSource[];
}>;

export function resolveFlowLanguage(sinks: readonly FlowSink[]): Readonly<{
  language: string;
  document: Readonly<{ filePath: string }> | null;
}> {
  const languages = new Set<string>();
  const paths = new Set<string>();
  let onlyFileDocuments = true;
  for (const sink of sinks) {
    if (sink.kind === "program") {
      languages.add(sink.language);
      onlyFileDocuments = false;
    } else if (sink.kind === "file" || sink.kind === "file-fragment") {
      if (sink.kind === "file-fragment") onlyFileDocuments = false;
      const language = langFromPath(sink.path);
      if (language !== null) {
        languages.add(language);
        if (sink.kind === "file") paths.add(sink.path);
      }
    }
  }
  return {
    language: languages.size === 1 ? [...languages][0]! : "text",
    document:
      onlyFileDocuments && paths.size === 1
        ? { filePath: [...paths][0]! }
        : null,
  };
}

export function isFileWriteFlow(sinks: readonly FlowSink[]): boolean {
  return (
    sinks.some((sink) => sink.kind === "file") &&
    sinks.every(
      (sink) =>
        sink.kind === "file" ||
        sink.kind === "discard" ||
        sink.kind === "tool-output",
    )
  );
}

function textSegment(start: number, end: number): SourceSegment | null {
  if (end <= start) return null;
  return { kind: "text", span: { start, end } };
}

function plainNode(language: string, text: string): SourceNode {
  return {
    language,
    text,
    segments: [{ kind: "text", span: { start: 0, end: text.length } }],
  };
}

function shouldUseRichPresentation(
  layout: FlowSource["layout"],
  language: string,
): boolean {
  if (
    layout !== "block" ||
    language === "bash" ||
    language === "shell" ||
    language === "shellscript"
  ) {
    return false;
  }
  return language !== "" && language !== "text" && language !== "shell-output";
}

function selectCandidates(candidates: readonly FlowSource[]): FlowSource[] {
  const sorted = [...candidates].sort(
    (a, b) =>
      a.span.start - b.span.start ||
      b.span.end - b.span.start - (a.span.end - a.span.start),
  );
  const selected: FlowSource[] = [];
  let coveredUntil = -1;
  for (const candidate of sorted) {
    if (candidate.span.start < coveredUntil) continue;
    const previous = selected.at(-1);
    if (
      previous?.span.start === candidate.span.start &&
      previous.span.end === candidate.span.end
    )
      continue;
    selected.push(candidate);
    coveredUntil = Math.max(coveredUntil, candidate.span.end);
  }
  return selected;
}

function buildSegments(
  source: string,
  candidates: readonly FlowSource[],
): SourceSegment[] {
  const segments: SourceSegment[] = [];
  let cursor = 0;
  for (const candidate of candidates) {
    if (candidate.span.start < cursor || candidate.span.end > source.length)
      throw new Error("source-tree candidate span invariant");
    const { language, document } = resolveFlowLanguage(candidate.sinks);
    if (
      candidate.layout === "inline" &&
      candidate.child === null &&
      language === "text"
    )
      continue;
    const before = textSegment(cursor, candidate.span.start);
    if (before) segments.push(before);
    const content =
      candidate.child === null
        ? plainNode(language, candidate.value.text)
        : buildFlowSourceTree(candidate.child);
    segments.push({
      kind: "embed",
      span: candidate.span,
      content,
      origin: candidate.origin,
      projection: candidate.value.projection,
      document: document ?? undefined,
      presentation: shouldUseRichPresentation(
        candidate.layout,
        content.language,
      )
        ? { kind: "rich" }
        : undefined,
    });
    cursor = candidate.span.end;
  }
  const after = textSegment(cursor, source.length);
  if (after) segments.push(after);
  return segments;
}

export function buildFlowSourceTree(document: FlowDocument): SourceNode {
  return {
    language: document.language,
    text: document.text,
    segments: buildSegments(document.text, selectCandidates(document.sources)),
  };
}

export function sliceFlowValue(
  value: FlowValue,
  childStart: number,
): FlowValue {
  const points = value.projection.points;
  const next = points.findIndex((point) => point.child >= childStart);
  if (next < 0 || childStart < 0)
    throw new Error("Flow value slice is out of bounds");
  const first = points[next]!;
  let parentStart = first.parent;
  if (first.child !== childStart) {
    const previous = points[next - 1]!;
    if (first.child - previous.child !== first.parent - previous.parent)
      throw new Error("Flow value slice crosses a projected unit");
    parentStart -= first.child - childStart;
  }
  return {
    text: value.text.slice(childStart),
    projection: {
      points: [
        { child: 0, parent: 0 },
        ...points
          .slice(next + (first.child === childStart ? 1 : 0))
          .map((point) => ({
            child: point.child - childStart,
            parent: point.parent - parentStart,
          })),
      ],
    },
  };
}

export function clipFlowSources(
  document: FlowDocument,
  cut: number,
  text: string,
): FlowDocument {
  if (cut < 0 || cut > text.length)
    throw new Error("Flow source clipping is out of bounds");
  const sources: FlowSource[] = [];
  for (const source of document.sources) {
    if (source.span.start >= cut) continue;
    if (source.span.end <= cut) {
      sources.push(source);
      continue;
    }

    if (source.child !== null)
      throw new Error("Cannot clip a flow source with a child");
    const parent = cut - source.span.start;
    const points = source.value.projection.points;
    const index = points.findIndex((point) => point.parent >= parent);
    if (index < 1)
      throw new Error("Flow source clipping is outside its projection");
    const before = points[index - 1]!;
    const after = points[index]!;
    let child = after.child;
    if (after.parent !== parent) {
      if (after.parent - before.parent !== after.child - before.child) continue;
      child = before.child + parent - before.parent;
    }
    sources.push({
      ...source,
      span: { start: source.span.start, end: cut },
      value: {
        text: source.value.text.slice(0, child),
        projection: { points: [...points.slice(0, index), { parent, child }] },
      },
    });
  }
  return { ...document, text, sources };
}
