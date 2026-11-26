import { AsyncLruCache } from "./asyncLruCache";
import { analyzeCodeModeCell } from "./codeModeFlow";
import {
  resolveFlowLanguage,
  type FlowDocument,
  type FlowSource,
} from "./contentFlow";
import { analyzePythonScript } from "./pythonFlow";
import {
  getCachedParsedShellDocument,
  loadParsedShellDocument,
  type ParseResult,
} from "./shellParser";
import { shellFlowDocument } from "./shellSourceTree";
import { loadTreeSitterLanguage } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

export type EmbeddedLanguage = "bash" | "codex-code-mode" | "python";

type EmbeddedAnalyzer = {
  peek(text: string): FlowDocument | null | undefined;
  load(text: string): Promise<FlowDocument | null>;
};

function parsedShellFlow(parsed: ParseResult): FlowDocument | null {
  if (!parsed.ok) return null;
  const flow = shellFlowDocument(parsed.document);
  return "ok" in flow ? null : flow;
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
      source.sinks.length > 0 &&
      source.sinks.every((sink) => sink.kind === "program")
    ) {
      const { language } = resolveFlowLanguage(source.sinks);
      if (language !== "text") yield { source, language };
    }
  }
}

type PendingChild = { source: FlowSource; language: EmbeddedLanguage };

function* pendingChildren(document: FlowDocument): Generator<PendingChild> {
  for (const { source, language } of pendingProgramSources(document)) {
    if (Object.hasOwn(registry, language)) {
      yield { source, language: language as EmbeddedLanguage };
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
    Array.from(sources, async ({ source, language }) => {
      const child = await analyzeEmbedded(language, source.value.text);
      if (child !== null) children.set(source, child);
    }),
  );
  return withChildren(document, children);
}

function peekChildren(document: FlowDocument): FlowDocument | undefined {
  const children = new Map<FlowSource, FlowDocument>();
  for (const { source, language } of pendingChildren(document)) {
    const child = getCachedEmbeddedAnalysis(language, source.value.text);
    if (child === undefined) return undefined;
    if (child !== null) children.set(source, child);
  }
  return withChildren(document, children);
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
    peek(text) {
      const parsed = getCachedParsedShellDocument(text);
      if (parsed === undefined) return undefined;
      const flow = parsedShellFlow(parsed);
      return flow === null ? null : peekChildren(flow);
    },
    load(text) {
      return loadParsedShellDocument(text).then(
        (parsed) => {
          const flow = parsedShellFlow(parsed);
          if (flow === null) return null;
          const sources = [...pendingChildren(flow)];
          return sources.length === 0 ? flow : attachChildren(flow, sources);
        },
        () => null,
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
  language: EmbeddedLanguage,
  text: string,
): Promise<FlowDocument | null> {
  return registry[language].load(text);
}

export function getCachedEmbeddedAnalysis(
  language: EmbeddedLanguage,
  text: string,
): FlowDocument | null | undefined {
  return registry[language].peek(text);
}
