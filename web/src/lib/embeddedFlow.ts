import { AsyncLruCache } from "./asyncLruCache";
import { analyzeCodeModeCell } from "./codeModeFlow";
import {
  resolveFlowLanguage,
  toolOutput,
  unknownOutput,
  type OutputBinding,
  type ProcessOutput,
  type ProgramSink,
  type FlowDocument,
  type FlowSource,
} from "./contentFlow";
import { analyzePythonScript } from "./pythonFlow";
import { loadParsedShellDocument, type ParseResult } from "./shellParser";
import { shellFlowDocument } from "./shellSourceTree";
import { loadTreeSitterLanguage } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

export type EmbeddedLanguage = "bash" | "codex-code-mode" | "python";

export type EmbeddedMode = "streaming" | "final";

type EmbeddedAnalyzer = {
  peek(
    text: string,
    output: ProcessOutput,
    mode: EmbeddedMode,
  ): FlowDocument | null | undefined;
  load(
    text: string,
    output: ProcessOutput,
    mode: EmbeddedMode,
  ): Promise<FlowDocument | null>;
};

function parsedShellFlow(
  parsed: ParseResult,
  text: string,
  output: ProcessOutput,
): FlowDocument | null {
  if (parsed.ok) return shellFlowDocument(parsed.document, output);
  if (!("completePrefix" in parsed) || parsed.completePrefix === null)
    return null;
  return shellFlowDocument(parsed.completePrefix, output, text);
}

export function* pendingProgramSources(
  document: FlowDocument,
): Generator<{ source: FlowSource; language: string }> {
  for (const source of [...document.sources].sort(
    (a, b) => a.span.start - b.span.start,
  )) {
    if (source.child !== null) {
      yield* pendingProgramSources(source.child);
    } else if (
      source.sinks.some((sink) => sink.kind === "program") &&
      source.sinks.every(
        (sink) => sink.kind === "program" || sink.kind === "discard",
      )
    ) {
      const { language } = resolveFlowLanguage(source.sinks);
      if (language !== "text") yield { source, language };
    }
  }
}

type PendingChild = { source: FlowSource; program: ProgramSink };

export function toolProgram(language: EmbeddedLanguage): ProgramSink {
  return { kind: "program", language, channel: "argv", output: toolOutput };
}

function bindingKey(binding: OutputBinding): string {
  return binding.kind === "file"
    ? JSON.stringify([binding.kind, binding.path, binding.mode])
    : binding.kind;
}

function bashKey(
  text: string,
  { stdout, stderr }: ProcessOutput,
  mode: EmbeddedMode,
): string {
  return JSON.stringify([mode, text, bindingKey(stdout), bindingKey(stderr)]);
}

function* pendingChildren(document: FlowDocument): Generator<PendingChild> {
  for (const { source, language } of pendingProgramSources(document)) {
    if (Object.hasOwn(registry, language)) {
      const programs = source.sinks.filter((sink) => sink.kind === "program");
      const first = programs[0]!;
      const output = { ...first.output };
      for (const { output: binding } of programs.slice(1)) {
        if (bindingKey(output.stdout) !== bindingKey(binding.stdout))
          output.stdout = unknownOutput.stdout;
        if (bindingKey(output.stderr) !== bindingKey(binding.stderr))
          output.stderr = unknownOutput.stderr;
      }
      yield { source, program: { ...first, output } };
    }
  }
}

function withChildren(
  document: FlowDocument,
  children: ReadonlyMap<FlowSource, FlowDocument>,
): FlowDocument {
  if (children.size === 0) return document;
  let changed = false;
  const sources: FlowSource[] = [];
  for (const source of document.sources) {
    const child =
      source.child === null
        ? (children.get(source) ?? null)
        : withChildren(source.child, children);
    if (child === source.child) {
      sources.push(source);
    } else {
      changed = true;
      sources.push({ ...source, child });
    }
  }
  return changed ? { ...document, sources } : document;
}

async function attachChildren(
  document: FlowDocument,
  sources: Iterable<PendingChild>,
): Promise<FlowDocument> {
  const children = new Map<FlowSource, FlowDocument>();
  await Promise.all(
    Array.from(sources, async ({ source, program }) => {
      const child = await analyzeEmbedded(program, source.value.text, "final");
      if (child !== null) children.set(source, child);
    }),
  );
  return withChildren(document, children);
}

const bashCache = new AsyncLruCache<FlowDocument | null>(8);
const finalBashFlows = new WeakSet<FlowDocument>();

export function isFinalBashFlow(flow: FlowDocument): boolean {
  return finalBashFlows.has(flow);
}

async function loadBash(
  text: string,
  output: ProcessOutput,
): Promise<FlowDocument | null> {
  const flow = await loadParsedShellDocument(text).then(
    (parsed) => parsedShellFlow(parsed, text, output),
    () => null,
  );
  if (flow === null) return null;
  const document = await attachChildren(flow, pendingChildren(flow));
  const sources = document.sources.map((source) => {
    if (
      source.child !== null ||
      source.origin.attributes?.ownsWholeCommand !== true
    )
      return source;
    return {
      ...source,
      origin: {
        ...source.origin,
        attributes: { ...source.origin.attributes, ownsWholeCommand: false },
      },
    };
  });
  const finalFlow = { ...document, sources };
  finalBashFlows.add(finalFlow);
  return finalFlow;
}

const codeModeCache = new AsyncLruCache<FlowDocument>(8);
const pythonCache = new AsyncLruCache<FlowDocument | null>(8);

async function loadCodeModeCell(text: string): Promise<FlowDocument> {
  const document = await withTreeSitterTree("javascript", text, (root) =>
    analyzeCodeModeCell(root, text),
  );
  return attachChildren(document, pendingChildren(document));
}

async function loadPython(text: string): Promise<FlowDocument | null> {
  const available = await loadTreeSitterLanguage("python").then(
    () => true,
    () => false,
  );
  return available
    ? withTreeSitterTree("python", text, (root) =>
        analyzePythonScript(root, text),
      )
    : null;
}

const registry: Record<EmbeddedLanguage, EmbeddedAnalyzer> = {
  bash: {
    peek(text, output, mode) {
      return bashCache.peek(
        bashKey(text, output, mode === "streaming" ? "final" : mode),
      );
    },
    load(text, output, mode) {
      return bashCache.load(bashKey(text, output, mode), () =>
        mode === "streaming"
          ? registry.bash.load(text, output, "final")
          : loadBash(text, output),
      );
    },
  },
  "codex-code-mode": {
    peek(text) {
      return codeModeCache.peek(text);
    },
    load(text) {
      return codeModeCache.load(text, () => loadCodeModeCell(text));
    },
  },
  python: {
    peek(text) {
      return pythonCache.peek(text);
    },
    load(text) {
      return pythonCache.load(text, () => loadPython(text));
    },
  },
};

export function analyzeEmbedded(
  program: ProgramSink,
  text: string,
  mode: EmbeddedMode = "final",
): Promise<FlowDocument | null> {
  if (mode === "streaming" && program.language !== "bash")
    throw new Error("Streaming embedded analysis requires Bash");
  return registry[program.language as EmbeddedLanguage].load(
    text,
    program.output,
    mode,
  );
}

export function getCachedEmbeddedAnalysis(
  program: ProgramSink,
  text: string,
  mode: EmbeddedMode = "final",
): FlowDocument | null | undefined {
  if (mode === "streaming" && program.language !== "bash")
    throw new Error("Streaming embedded analysis requires Bash");
  return registry[program.language as EmbeddedLanguage].peek(
    text,
    program.output,
    mode,
  );
}
