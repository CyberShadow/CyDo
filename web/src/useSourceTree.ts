import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import { buildFlowSourceTree, type FlowDocument } from "./lib/contentFlow";
import {
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  toolProgram,
  type EmbeddedLanguage,
  type EmbeddedMode,
} from "./lib/embeddedFlow";
import type { SourceNode } from "./lib/sourceTree";

type SourceTreeAnalysis = {
  flow: FlowDocument;
  tree: SourceNode;
};

type SourceTreeFrame = {
  text: string;
  analysis: SourceTreeAnalysis | null;
};

function sourceTreeFrame(
  text: string,
  flow: FlowDocument | null,
): SourceTreeFrame {
  return {
    text,
    analysis: flow === null ? null : { flow, tree: buildFlowSourceTree(flow) },
  };
}

export function useSourceTree(
  language: "bash",
  text: string,
  mode: EmbeddedMode,
): SourceTreeFrame;
export function useSourceTree(
  language: Exclude<EmbeddedLanguage, "bash">,
  text: string,
  mode?: "final",
): SourceTreeFrame;
export function useSourceTree(
  language: EmbeddedLanguage,
  text: string,
  mode: EmbeddedMode = "final",
): SourceTreeFrame {
  const nextId = useRef(0);
  const request = useMemo(() => {
    const program = toolProgram(language);
    return {
      id: ++nextId.current,
      program,
      text,
      mode,
      cached: getCachedEmbeddedAnalysis(program, text, mode),
    };
  }, [language, text, mode]);
  const [settled, setSettled] = useState<{
    id: number;
    frame: SourceTreeFrame;
  } | null>(null);

  useEffect(() => {
    const { id, program, text, mode, cached } = request;
    if (cached !== undefined) return;
    function complete(flow: FlowDocument | null) {
      setSettled((previous) =>
        id > (previous?.id ?? 0)
          ? { id, frame: sourceTreeFrame(text, flow) }
          : previous,
      );
    }
    const settledCache = getCachedEmbeddedAnalysis(program, text, mode);
    if (settledCache !== undefined) {
      complete(settledCache);
      return;
    }
    void analyzeEmbedded(program, text, mode).then(complete, () => {
      complete(null);
    });
  }, [request]);

  if (request.cached !== undefined && request.id > (settled?.id ?? 0)) {
    const frame = sourceTreeFrame(text, request.cached);
    setSettled({ id: request.id, frame });
    return frame;
  }
  return settled?.frame ?? sourceTreeFrame(text, null);
}
