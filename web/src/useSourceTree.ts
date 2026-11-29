import { useEffect, useState } from "preact/hooks";
import { buildFlowSourceTree, type FlowDocument } from "./lib/contentFlow";
import {
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  toolProgram,
  type EmbeddedLanguage,
} from "./lib/embeddedFlow";
import type { SourceNode } from "./lib/sourceTree";

type SourceTreeAnalysis = {
  flow: FlowDocument;
  tree: SourceNode;
};

function sourceTreeAnalysis(
  flow: FlowDocument | null,
): SourceTreeAnalysis | null {
  return flow === null ? null : { flow, tree: buildFlowSourceTree(flow) };
}

type SourceTreeState = {
  language: EmbeddedLanguage;
  text: string | null;
  analysis: SourceTreeAnalysis | null;
};

function cachedSourceTree(
  language: EmbeddedLanguage,
  text: string | null,
): SourceTreeAnalysis | null {
  if (text === null) return null;
  const cached = getCachedEmbeddedAnalysis(toolProgram(language), text);
  return sourceTreeAnalysis(cached ?? null);
}

export function useSourceTree(
  language: EmbeddedLanguage,
  text: string | null,
): SourceTreeAnalysis | null {
  const [state, setState] = useState<SourceTreeState>(() => ({
    language,
    text,
    analysis: cachedSourceTree(language, text),
  }));

  useEffect(() => {
    if (text === null) {
      setState({ language, text, analysis: null });
      return;
    }
    const cached = getCachedEmbeddedAnalysis(toolProgram(language), text);
    if (cached !== undefined) {
      setState({
        language,
        text,
        analysis: sourceTreeAnalysis(cached),
      });
      return;
    }

    let active = true;
    void analyzeEmbedded(toolProgram(language), text).then(
      (flow) => {
        if (active) {
          setState({
            language,
            text,
            analysis: sourceTreeAnalysis(flow),
          });
        }
      },
      () => {
        if (active) setState({ language, text, analysis: null });
      },
    );
    return () => {
      active = false;
    };
  }, [language, text]);

  if (state.language === language && state.text === text) return state.analysis;
  if (text === null) return null;
  const cached = getCachedEmbeddedAnalysis(toolProgram(language), text);
  if (cached !== undefined) return sourceTreeAnalysis(cached);
  if (
    state.language === language &&
    state.analysis !== null &&
    text.startsWith(state.analysis.flow.text)
  )
    return sourceTreeAnalysis({ ...state.analysis.flow, text });
  return null;
}
