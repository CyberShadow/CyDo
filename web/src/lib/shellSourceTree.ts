import type { FlowDocument, FlowSource, ProcessOutput } from "./contentFlow";
import {
  type ParsedShellDocument,
  type ParsedShellHeredocRedirect,
} from "./shellParser";
import { shellDescriptors } from "./shellFdTable";
import {
  descriptorSinks,
  ownsWholeCommand,
  shellInvocations,
  stdinConsumerSinks,
  suppressedCommands,
  type ShellInvocation,
} from "./shellCommandModel";
import { literalOutput } from "./shellStreamModel";
import type { SourceSegment } from "./sourceTree";

type RecordSourceEnd = (source: FlowSource, syntaxEnd: number) => void;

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
  output: ProcessOutput,
  isPartial: boolean,
): FlowSource {
  const { payload, interpreter } = invocation;
  const attributes: Record<string, string | number | boolean> = {
    quote: payload.quoteKind ?? "projected",
  };
  if (interpreter.language === "bash")
    attributes.ownsWholeCommand =
      !isPartial && ownsWholeCommand(document, invocation);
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
        output,
      },
    ],
    child: null,
  };
}

export function analyzeShellDocument(
  document: ParsedShellDocument,
  inherited: ProcessOutput,
  descriptorsFor = shellDescriptors(document, inherited).forCommand,
  text = document.source,
  recordSourceEnd?: RecordSourceEnd,
): FlowDocument {
  const isPartial = text !== document.source;
  const sources: FlowSource[] = [];
  function addSource(source: FlowSource, syntaxEnd: number) {
    sources.push(source);
    recordSourceEnd?.(source, syntaxEnd);
  }
  const suppressed = suppressedCommands(document);
  for (const invocation of shellInvocations(document, suppressed))
    addSource(
      invocationSource(
        document,
        invocation,
        descriptorsFor(invocation.commandId).output,
        isPartial,
      ),
      invocation.payload.rawSpan.end,
    );
  for (const command of document.commands) {
    const recipe = literalOutput(document, command.id);
    if (recipe === null) continue;
    let sinks;
    for (const part of recipe) {
      if (part.kind !== "authored" || part.projection === null) continue;
      const { projection } = part;
      sinks ??= descriptorSinks(
        document,
        command.id,
        1,
        descriptorsFor,
        descriptorsFor(command.id),
        suppressed,
      );
      addSource(
        {
          span: projection.span,
          layout: "inline",
          origin: { language: "bash", construct: part.construct },
          value: { text: part.text, projection: { points: projection.points } },
          sinks,
          child: null,
        },
        part.rawEnd,
      );
    }
  }
  for (const redirect of document.redirects) {
    if (redirect.kind !== "heredoc") continue;
    const descriptors = descriptorsFor(redirect.ownerId);
    const stdin = descriptors.table.get(0)!;
    const span = redirect.contentSpan;
    const text = document.source.slice(span.start, span.end);
    const points = [{ child: 0, parent: 0 }];
    if (text.length > 0)
      points.push({ child: text.length, parent: text.length });
    addSource(
      {
        span,
        layout: "block",
        origin: heredocOrigin(redirect),
        value: { text, projection: { points } },
        sinks:
          stdin.kind === "source" && stdin.redirectId === redirect.id
            ? stdinConsumerSinks(
                document,
                redirect.ownerId,
                descriptorsFor,
                descriptors,
                suppressed,
              )
            : [unknownSink],
        child: null,
      },
      redirect.terminatorSpan.end,
    );
  }
  return { language: "bash", text, sources };
}

export function shellFlowDocument(
  document: ParsedShellDocument,
  inherited: ProcessOutput,
  text = document.source,
  recordSourceEnd?: RecordSourceEnd,
): FlowDocument {
  return analyzeShellDocument(
    document,
    inherited,
    undefined,
    text,
    recordSourceEnd,
  );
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
