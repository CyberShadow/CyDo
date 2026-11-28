import { type FlowDocument, type FlowSource } from "./contentFlow";
import {
  assertValidParsedShellDocument,
  type ParsedShellDocument,
  type ParsedShellHeredocRedirect,
} from "./shellParser";
import { shellFdTable } from "./shellFdTable";
import {
  ownsWholeCommand,
  shellInvocations,
  stdinConsumerSinks,
  type ShellInvocation,
} from "./shellCommandModel";
import type { SourceSegment } from "./sourceTree";

type SourceEmbedSegment = Extract<SourceSegment, { kind: "embed" }>;

const unknownSink = { kind: "unknown" } as const;

function heredocOrigin(
  redirect: ParsedShellHeredocRedirect,
): FlowSource["origin"] {
  return {
    language: "bash",
    construct: "heredoc-body",
    attributes: {
      delimiter: redirect.delimiter.value,
      quoted: redirect.delimiter.quoted,
      supportsExitReentry: false,
    },
  };
}

function invocationSource(
  document: ParsedShellDocument,
  invocation: ShellInvocation,
): FlowSource {
  const { payload, interpreter } = invocation;
  const attributes: Record<string, string | number | boolean> = {
    quote: payload.quoteKind ?? "projected",
  };
  if (interpreter.language === "bash")
    attributes.ownsWholeCommand = ownsWholeCommand(document, invocation);
  return {
    span: payload.projection.span,
    layout: "inline",
    origin: {
      language: "bash",
      construct: "command-wrapper-payload",
      attributes,
    },
    value: {
      text: payload.text,
      projection: { points: payload.projection.points },
    },
    sinks: [
      {
        kind: "program",
        language: interpreter.language,
        channel: "argv",
      },
    ],
    child: null,
  };
}

export function analyzeShellDocument(
  document: ParsedShellDocument,
): FlowDocument {
  const sources: FlowSource[] = [];
  for (const invocation of shellInvocations(document))
    sources.push(invocationSource(document, invocation));
  for (const redirect of document.redirects) {
    if (redirect.kind !== "heredoc") continue;
    const stdin = shellFdTable(document, redirect.ownerId).get(0)!;
    const span = redirect.contentSpan;
    const text = document.source.slice(span.start, span.end);
    const points = [{ child: 0, parent: 0 }];
    if (text.length > 0)
      points.push({ child: text.length, parent: text.length });
    sources.push({
      span,
      layout: "block",
      origin: heredocOrigin(redirect),
      value: { text, projection: { points } },
      sinks:
        stdin.kind === "source" && stdin.redirectId === redirect.id
          ? stdinConsumerSinks(document, redirect.ownerId)
          : [unknownSink],
      child: null,
    });
  }
  return { language: "bash", text: document.source, sources };
}

export function shellFlowDocument(document: ParsedShellDocument): FlowDocument {
  assertValidParsedShellDocument(document);
  return analyzeShellDocument(document);
}

export function hasProgramStdinBlock(flow: FlowDocument): boolean {
  return flow.sources.some(
    (source) =>
      (source.layout === "block" &&
        source.origin.construct === "heredoc-body" &&
        source.sinks.length > 0 &&
        source.sinks.every(
          (sink) => sink.kind === "program" && sink.channel === "stdin",
        )) ||
      (source.child?.language === "bash" &&
        source.sinks.some(
          (sink) => sink.kind === "program" && sink.language === "bash",
        ) &&
        hasProgramStdinBlock(source.child)),
  );
}

export function isShellCommandWrapperEmbed(
  segment: SourceEmbedSegment,
): boolean {
  return (
    segment.origin?.language === "bash" &&
    segment.origin.construct === "command-wrapper-payload" &&
    segment.projection != null &&
    segment.content.language === "bash"
  );
}
