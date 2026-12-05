import { useEffect, useState } from "preact/hooks";
import { buildFlowSourceTree, type FlowDocument } from "./lib/contentFlow";
import {
  analyzeEmbedded,
  getCachedEmbeddedAnalysis,
  isFinalBashFlow,
  toolProgram,
  type EmbeddedLanguage,
  type EmbeddedMode,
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
  mode: EmbeddedMode;
  text: string | null;
  analysis: SourceTreeAnalysis | null;
};

function cachedSourceTree(
  language: EmbeddedLanguage,
  text: string | null,
  mode: EmbeddedMode,
): SourceTreeAnalysis | null {
  if (text === null) return null;
  const cached = getCachedEmbeddedAnalysis(toolProgram(language), text, mode);
  return sourceTreeAnalysis(cached ?? null);
}

export function useSourceTree(
  language: "bash",
  text: string | null,
  mode: EmbeddedMode,
): SourceTreeAnalysis | null;
export function useSourceTree(
  language: Exclude<EmbeddedLanguage, "bash">,
  text: string | null,
  mode?: "final",
): SourceTreeAnalysis | null;
export function useSourceTree(
  language: EmbeddedLanguage,
  text: string | null,
  mode: EmbeddedMode = "final",
): SourceTreeAnalysis | null {
  const [state, setState] = useState<SourceTreeState>(() => ({
    language,
    mode,
    text,
    analysis: cachedSourceTree(language, text, mode),
  }));

  useEffect(() => {
    if (text === null) {
      setState({ language, mode, text, analysis: null });
      return;
    }
    const cached = getCachedEmbeddedAnalysis(toolProgram(language), text, mode);
    if (cached !== undefined) {
      setState({
        language,
        mode,
        text,
        analysis: sourceTreeAnalysis(cached),
      });
      return;
    }

    let active = true;
    void analyzeEmbedded(toolProgram(language), text, mode).then(
      (flow) => {
        if (active) {
          setState({
            language,
            mode,
            text,
            analysis: sourceTreeAnalysis(flow),
          });
        }
      },
      () => {
        if (active) setState({ language, mode, text, analysis: null });
      },
    );
    return () => {
      active = false;
    };
  }, [language, text, mode]);

  if (state.language === language && state.text === text) {
    if (state.mode === mode) return state.analysis;
    if (
      mode === "final" &&
      state.analysis !== null &&
      isFinalBashFlow(state.analysis.flow)
    )
      return state.analysis;
  }
  if (text === null) return null;
  const cached = getCachedEmbeddedAnalysis(toolProgram(language), text, mode);
  if (cached !== undefined) return sourceTreeAnalysis(cached);
  if (
    state.language === language &&
    state.mode === mode &&
    state.analysis !== null &&
    text.startsWith(state.analysis.flow.text)
  )
    return sourceTreeAnalysis({ ...state.analysis.flow, text });
  return null;
}
